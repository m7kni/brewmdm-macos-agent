import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

package protocol ScriptWorkTransport: Sendable {
  func scriptWork(after issuedAtFloor: UInt64, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse
  func scriptRun(_ body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse
  func scriptRunnerStatus(_ body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse
}

extension URLSessionAgentHTTPTransport: ScriptWorkTransport {
  package func scriptWork(
    after issuedAtFloor: UInt64, credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Int(ScriptWorkLimitsV1.envelopeBytes),
      path: "/agent/v1/scripts/work",
      queryItems: [URLQueryItem(name: "after", value: String(issuedAtFloor))],
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
  }

  package func scriptRun(_ body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Int(ScriptWorkLimitsV1.runBytes),
      path: "/agent/v1/scripts/runs",
      idempotencyKey: nil,
      credential: credential
    )
  }

  package func scriptRunnerStatus(
    _ body: Data, credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      method: "PUT",
      body: body,
      bodyLimit: Int(ScriptWorkLimitsV1.statusBytes),
      path: "/agent/v1/scripts/status",
      idempotencyKey: nil,
      credential: credential
    )
  }
}

/// Carries signed script work to the root script runner and its answers back. It has no authority
/// over either: the runner checks the server's signature itself, and only root can write a result.
/// The caller's cycle drives every retry.
package struct ScriptWorkCourier: Sendable {
  /// What has reached the server, for one enrolment.
  struct Journal: Codable, Equatable, Sendable {
    var enrollment: String
    var statusDigest: String?
    var sentResults: Set<String> = []
  }

  private static let workName = "script-work.v1.json"
  private static let workTemporaryName = ".script-work.v1.json.tmp"
  private static let journalName = "script-work-sent.v1.json"
  private static let journalTemporaryName = ".script-work-sent.v1.json.tmp"
  private static let statusFile = "status.v1.json"
  /// For the runner to end a script that used all its time and to write the result.
  private static let endingMilliseconds: UInt64 = 60_000

  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any ScriptWorkTransport
  private let enrollment: String
  private let resultsDirectory: String
  private let resultsOwner: uid_t
  private let work: DarwinAtomicStateFile
  private let journalFile: DarwinAtomicStateFile

  package init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any ScriptWorkTransport,
    enrollment: String,
    directory: String = "/private/var/db/brewmdm",
    resultsDirectory: String = "/private/var/db/brewmdm-scripts/results",
    resultsOwner: uid_t = 0
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.enrollment = enrollment
    self.resultsDirectory = resultsDirectory
    self.resultsOwner = resultsOwner
    work = DarwinAtomicStateFile(
      directory: directory, name: Self.workName, temporaryName: Self.workTemporaryName,
      maximumBytes: Int(ScriptWorkLimitsV1.envelopeBytes)
    )
    journalFile = DarwinAtomicStateFile(
      directory: directory, name: Self.journalName, temporaryName: Self.journalTemporaryName,
      maximumBytes: 256 * 1024
    )
  }

  /// True when the runner has never started on this Mac. The policy's scripts then run as before.
  package static func runnerIsAbsent(
    resultsDirectory: String = "/private/var/db/brewmdm-scripts/results"
  ) -> Bool {
    var status = stat()
    return lstat(resultsDirectory + "/" + statusFile, &status) != 0 && errno == ENOENT
  }

  /// Sends the runner's status and results, then fetches its work. True only when the server says
  /// that it has no such route, so its scripts arrive in the policy, and work from an earlier answer
  /// has ended. Otherwise no script may run from the policy in this cycle, or one could run twice.
  package func exchange() async -> Bool {
    var journal = readJournal()
    let statusBytes = try? readResultFile(Self.statusFile, maximumBytes: Int(ScriptWorkLimitsV1.statusBytes))
    let status = statusBytes.flatMap { try? ScriptWorkProtocolV1.decodeStatus($0) }
    // Neither of these may hold back new work, which can withdraw a script.
    if let statusBytes, status != nil { try? await send(status: statusBytes, &journal) }
    try? await sendResults(&journal)
    do {
      let floor = status?.issuedAtFloor ?? 0
      let answer = try await withSession { try await transport.scriptWork(after: floor, credential: $0) }
      if answer.statusCode == 404 { return try endStoredWork() }
      // The server offers this Mac nothing now, so work from an earlier answer must not start. A
      // script that has begun goes on, and its result is another file.
      if answer.statusCode == 204 { try work.remove() }
      if answer.statusCode == 200, !answer.body.isEmpty, (try? work.read()) != answer.body {
        // The runner starts when this file changes, so the same work is not written again.
        try work.replace(answer.body)
      }
      return false
    } catch {
      return false
    }
  }

  /// True when the runner can no longer be busy with stored work, which is then gone. Work that is
  /// still good stays: the runner goes on with it, and it counts again if the route comes back.
  private func endStoredWork() throws -> Bool {
    if let stored = try? work.read(), let expiresAt = Self.expiry(of: stored) {
      // The last script may start just before the work expires and use its whole time.
      let end = expiresAt + ScriptWorkLimitsV1.libraryTimeoutMilliseconds + Self.endingMilliseconds
      guard UInt64(max(0, Date().timeIntervalSince1970 * 1000)) >= end else { return false }
    }
    try work.remove()
    return true
  }

  /// Read without the signature, so it is no authority. It can only hold back this account's own
  /// scripts. Nil for bytes that the runner would refuse as well.
  private static func expiry(of document: Data) -> UInt64? {
    struct Envelope: Decodable { let payload: String }
    guard let envelope = try? JSONDecoder().decode(Envelope.self, from: document),
      let payload = try? DeviceAuthenticationProtocolV1.decodeCanonicalBase64URL(
        envelope.payload, expectedByteCount: envelope.payload.utf8.count * 3 / 4)
    else { return nil }
    return try? ScriptWorkProtocolV1.decodePayload(payload).expiresAt
  }

  // MARK: - Status and results

  private func send(status: Data, _ journal: inout Journal) async throws {
    let digest = SHA256.hash(data: status).map { String(format: "%02x", $0) }.joined()
    guard journal.statusDigest != digest else { return }
    let answer = try await withSession { try await transport.scriptRunnerStatus(status, credential: $0) }
    guard answer.statusCode == 204 else { return }
    journal.statusDigest = digest
    try save(journal)
  }

  private func sendResults(_ journal: inout Journal) async throws {
    let names = resultNames()
    let known = journal.sentResults
    journal.sentResults.formIntersection(names)
    if journal.sentResults != known { try save(journal) }
    for name in names where !journal.sentResults.contains(name) {
      guard let body = try? readResultFile(name, maximumBytes: Int(ScriptWorkLimitsV1.runBytes)) else { continue }
      let answer = try await withSession { try await transport.scriptRun(body, credential: $0) }
      switch answer.statusCode {
      case 200, 409, 422:
        // The server has it, or will never take it.
        journal.sentResults.insert(name)
        try save(journal)
      case 401, 404, 429, 500...599:
        // The server takes no result now. The next cycle starts again with this one.
        return
      default:
        // This one may go through later. The others need not wait for it.
        continue
      }
    }
  }

  /// Oldest first: a result's name starts with its time.
  private func resultNames() -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: resultsDirectory)) ?? []
    return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") && $0 != Self.statusFile }.sorted()
  }

  private func readResultFile(_ name: String, maximumBytes: Int) throws -> Data {
    let descriptor = open(resultsDirectory + "/" + name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard descriptor >= 0 else { throw DarwinAtomicStateFileError.unreadable }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var status = stat()
    guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, status.st_uid == resultsOwner,
      status.st_size > 0, status.st_size <= maximumBytes,
      let data = try handle.read(upToCount: maximumBytes)
    else { throw DarwinAtomicStateFileError.unreadable }
    return data
  }

  // MARK: - Session and journal

  private func withSession(
    _ request: (DeviceSessionCredential) async throws -> AgentHTTPResponse
  ) async throws -> AgentHTTPResponse {
    let credential = try await sessionAcquirer.acquireSession()
    let response = try await request(credential)
    guard response.statusCode == 401 else { return response }
    await sessionAcquirer.invalidateSession(rejectedCredential: credential)
    return try await request(try await sessionAcquirer.acquireSession())
  }

  /// A new enrolment has sent nothing yet.
  private func readJournal() -> Journal {
    let stored = (try? journalFile.read()).flatMap { try? JSONDecoder().decode(Journal.self, from: $0) }
    guard let stored, stored.enrollment == enrollment else { return Journal(enrollment: enrollment) }
    return stored
  }

  private func save(_ journal: Journal) throws {
    try journalFile.replace(JSONEncoder().encode(journal))
  }
}
