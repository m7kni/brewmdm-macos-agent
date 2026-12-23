import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("script work courier")
struct ScriptWorkCourierTests {
  @Test("only a server without the work route leaves scripts to the policy", arguments: [
    (200, false), (204, false), (401, false), (404, true), (422, false), (429, false), (503, false), (0, false),
  ])
  func policyScriptsNeedAMissingRoute(status: Int, policyScriptsMayRun: Bool) async throws {
    let server = try CourierServer()
    server.answer { $0.work = status }
    #expect(await server.courier().exchange() == policyScriptsMayRun)
  }

  @Test("new work is stored for the runner, and the same work is not written again")
  func storesNewWorkOnce() async throws {
    let server = try CourierServer()
    server.answer { $0.work = 200; $0.workBody = Data("first".utf8) }
    _ = await server.courier().exchange()
    #expect(server.storedWork() == Data("first".utf8))
    let written = server.workInode()
    _ = await server.courier().exchange()
    #expect(server.workInode() == written)

    server.answer { $0.workBody = Data("second".utf8) }
    _ = await server.courier().exchange()
    #expect(server.storedWork() == Data("second".utf8))
  }

  @Test("an answer that says nothing about the work leaves it alone", arguments: [0, 401, 422, 429, 500, 503])
  func keepsWorkWithoutAnAnswer(status: Int) async throws {
    let server = try CourierServer()
    server.answer { $0.work = 200; $0.workBody = Data("work".utf8) }
    _ = await server.courier().exchange()
    server.answer { $0.work = status }
    #expect(await server.courier().exchange() == false)
    #expect(server.storedWork() == Data("work".utf8))
  }

  @Test("stored work goes when the server has none for this Mac, and results do not")
  func dropsWorkTheServerNoLongerOffers() async throws {
    let server = try CourierServer()
    server.answer { $0.work = 200; $0.workBody = Data("work".utf8) }
    _ = await server.courier().exchange()
    #expect(server.storedWork() == Data("work".utf8))

    try server.placeResult("0000000000001.single.a.json")
    server.answer { $0.work = 204; $0.runs = [503] }
    #expect(await server.courier().exchange() == false)
    #expect(server.storedWork() == nil)
    // The result that did not get through is sent again, with no work left on the Mac.
    #expect(await server.courier().exchange() == false)
    #expect(server.seen.runs == ["0000000000001.single.a.json", "0000000000001.single.a.json"])

    // The same work can come back.
    server.answer { $0.work = 200 }
    _ = await server.courier().exchange()
    #expect(server.storedWork() == Data("work".utf8))
  }

  @Test("stored work holds policy scripts for its day when the work route goes away", arguments: [
    (0, false), (24 * 60 - 1, false), (24 * 60 + 1, true),
    // The runner allows a server clock that is five minutes ahead, and no more.
    (-4, false), (-10, true),
  ])
  func storedWorkHoldsPolicyScripts(ageMinutes: Int, policyScriptsMayRun: Bool) async throws {
    let server = try CourierServer()
    let document = try signedWork(ageMinutes: ageMinutes)
    server.answer { $0.work = 200; $0.workBody = document }
    #expect(await server.courier().exchange() == false)
    #expect(server.storedWork() == document)

    server.answer { $0.work = 404 }
    #expect(await server.courier().exchange() == policyScriptsMayRun)
    // It stays while it is good, and goes before the first policy script.
    #expect(server.storedWork() == (policyScriptsMayRun ? nil : document))
    #expect(await server.courier().exchange() == policyScriptsMayRun)
  }

  @Test("policy scripts wait for the runner's pass, however its work went", arguments: ["ended", "withdrawn"])
  func runningPassHoldsPolicyScripts(work: String) async throws {
    let server = try CourierServer()
    let document = try signedWork(ageMinutes: work == "ended" ? 26 * 60 : 0)
    server.answer { $0.work = 200; $0.workBody = document }
    _ = await server.courier().exchange()
    let pass = server.resultsDirectory + "/pass.v1"
    try Data().write(to: URL(fileURLWithPath: pass))
    if work == "withdrawn" {
      server.answer { $0.work = 204 }
      #expect(await server.courier().exchange() == false)
    }

    // No clock ends this wait: a script can sleep with its Mac.
    server.answer { $0.work = 404 }
    #expect(await server.courier().exchange() == false)
    #expect(await server.courier().exchange() == false)
    // The pass can start nothing more.
    #expect(server.storedWork() == nil)
    #expect(server.seen.runs.isEmpty)

    try FileManager.default.removeItem(atPath: pass)
    #expect(await server.courier().exchange())
  }

  @Test("the stored work is gone before the courier looks for a pass")
  func workGoesBeforeTheLook() async throws {
    let server = try CourierServer()
    server.answer { $0.work = 200; $0.workBody = Data("work".utf8) }
    _ = await server.courier().exchange()
    #expect(server.storedWork() != nil)

    // With the work file in the place of the results directory, a look for a pass fails for as long
    // as the work is there, and that counts as a pass. It finds none only once the work is gone.
    server.answer { $0.work = 404 }
    #expect(await server.courier(resultsDirectory: server.directory + "/script-work.v1.json").exchange())
    #expect(server.storedWork() == nil)
  }

  @Test("stored bytes that are not work are removed before policy scripts run")
  func unusableStoredWorkIsRemoved() async throws {
    let server = try CourierServer()
    server.answer { $0.work = 200; $0.workBody = Data("work".utf8) }
    _ = await server.courier().exchange()
    server.answer { $0.work = 404 }
    #expect(await server.courier().exchange())
    #expect(server.storedWork() == nil)
  }

  @Test("policy scripts do not run while stored work cannot be removed")
  func unremovableStoredWorkHoldsPolicyScripts() async throws {
    let server = try CourierServer()
    #expect(mkdir(server.directory + "/script-work.v1.json", 0o700) == 0)
    server.answer { $0.work = 404 }
    #expect(await server.courier().exchange() == false)
  }

  @Test("the runner's status is sent when it changes, and tells the server what was accepted")
  func sendsChangedStatus() async throws {
    let server = try CourierServer()
    _ = await server.courier().exchange()
    #expect(server.seen.floors == [0])
    try server.placeStatus(floor: 100)
    _ = await server.courier().exchange()
    _ = await server.courier().exchange()
    try server.placeStatus(floor: 200)
    _ = await server.courier().exchange()
    #expect(server.seen.floors == [0, 100, 100, 200])
    #expect(server.seen.statuses == 2)

    // A new enrolment has heard nothing yet.
    _ = await server.courier(enrollment: "other").exchange()
    #expect(server.seen.statuses == 3)
  }

  @Test("a failed status, result or journal does not hold back new work", arguments: ["status", "result", "journal"])
  func failuresDoNotHoldBackWork(fault: String) async throws {
    let server = try CourierServer()
    try server.placeStatus(floor: 100)
    try server.placeResult("0000000000001.single.a.json")
    server.answer { $0.work = 200; $0.workBody = Data("work".utf8) }
    switch fault {
    case "status": server.answer { $0.status = 0 }
    case "result": server.answer { $0.runs = [0] }
    default: #expect(mkdir(server.directory + "/.script-work-sent.v1.json.tmp", 0o700) == 0)
    }
    #expect(await server.courier().exchange() == false)
    #expect(server.seen.runs.count == 1)
    #expect(server.storedWork() == Data("work".utf8))
  }

  @Test("results go oldest first and once, and a conflict settles one", arguments: [200, 409, 422])
  func sendsResultsOnce(answer: Int) async throws {
    let server = try CourierServer()
    try server.placeResult("0000000000002.recurring.b.json")
    try server.placeResult("0000000000001.single.a.json")
    server.answer { $0.runs = [answer, answer] }
    _ = await server.courier().exchange()
    _ = await server.courier().exchange()
    #expect(server.seen.runs == ["0000000000001.single.a.json", "0000000000002.recurring.b.json"])
  }

  @Test("a failed result listing preserves sent results and still fetches work")
  func sentResultsSurviveListingFailure() async throws {
    let server = try CourierServer()
    let first = "0000000000001.single.a.json"
    let next = "0000000000002.recurring.b.json"
    try server.placeResult(first)
    _ = await server.courier().exchange()
    try #require(server.seen.runs == [first])

    let parked = server.directory + "/parked"
    try FileManager.default.moveItem(atPath: server.resultsDirectory, toPath: parked)
    _ = await server.courier().exchange()
    #expect(server.seen.floors == [0, 0])

    try FileManager.default.moveItem(atPath: parked, toPath: server.resultsDirectory)
    try server.placeResult(next)
    _ = await server.courier().exchange()
    #expect(server.seen.runs == [first, next])
  }

  @Test("a busy server gets the same result in the next cycle", arguments: [0, 404, 429, 503])
  func retriesResults(answer: Int) async throws {
    let server = try CourierServer()
    try server.placeResult("0000000000001.single.a.json")
    try server.placeResult("0000000000002.single.b.json")
    server.answer { $0.runs = [answer, 200, 200] }
    _ = await server.courier().exchange()
    #expect(server.seen.runs == ["0000000000001.single.a.json"])
    _ = await server.courier().exchange()
    #expect(server.seen.runs.dropFirst() == ["0000000000001.single.a.json", "0000000000002.single.b.json"])
  }

  @Test("an expired session is replaced once")
  func replacesTheSession() async throws {
    let server = try CourierServer()
    try server.placeResult("0000000000001.single.a.json")
    server.answer { $0.runs = [401, 200] }
    _ = await server.courier().exchange()
    #expect(server.seen.runs.count == 2)
    #expect(await server.sessions.invalidations == 1)
  }

  @Test("only plain files of the runner's owner are sent")
  func ignoresOtherFiles() async throws {
    let server = try CourierServer()
    try server.placeResult("0000000000001.single.a.json")
    let results = server.resultsDirectory
    #expect(symlink(results + "/0000000000001.single.a.json", results + "/0000000000002.single.b.json") == 0)
    #expect(mkfifo(results + "/0000000000003.single.c.json", 0o600) == 0)
    try Data("x".utf8).write(to: URL(fileURLWithPath: results + "/.result.v1.json.tmp"))
    _ = await server.courier(resultsOwner: geteuid() + 1).exchange()
    #expect(server.seen.runs.isEmpty)
    _ = await server.courier().exchange()
    #expect(server.seen.runs == ["0000000000001.single.a.json"])
  }

  @Test("the runner counts as absent only while it has no status")
  func noticesTheRunner() throws {
    let server = try CourierServer()
    #expect(ScriptWorkCourier.runnerIsAbsent(resultsDirectory: server.resultsDirectory))
    #expect(ScriptWorkCourier.runnerIsAbsent(resultsDirectory: server.resultsDirectory + "/none"))
    try server.placeStatus(floor: 1)
    #expect(!ScriptWorkCourier.runnerIsAbsent(resultsDirectory: server.resultsDirectory))
  }

  @Test("each route gets exactly the headers the server allows")
  func wireContract() async throws {
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://device.example.invalid")),
      protocolClasses: [CourierURLProtocol.self]
    )
    let credential = try DeviceSessionCredential(bytes: Data(0..<32))
    _ = try await transport.scriptWork(after: 7, credential: credential)
    _ = try await transport.scriptRun(Data("{}".utf8), credential: credential)
    _ = try await transport.scriptRunnerStatus(Data("{}".utf8), credential: credential)
    let requests = CourierURLProtocol.captured.withLock { $0 }
    #expect(requests.map(\.httpMethod) == ["GET", "POST", "PUT"])
    #expect(requests.map { $0.url?.path } == [
      "/agent/v1/scripts/work", "/agent/v1/scripts/runs", "/agent/v1/scripts/status",
    ])
    #expect(requests.map { $0.url?.query } == ["after=7", nil, nil])
    #expect(requests.map { $0.value(forHTTPHeaderField: "Content-Type") } == [
      nil, "application/json", "application/json",
    ])
    for request in requests {
      #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == nil)
      #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
      #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)
    }
  }
}

/// Work in the form a server sends it. The courier does not check the signature, so this one is empty.
private func signedWork(ageMinutes: Int) throws -> Data {
  let now = UInt64(Date().timeIntervalSince1970 * 1000)
  let issuedAt = UInt64(Int64(now) - Int64(ageMinutes) * 60_000)
  let payload = ScriptWorkPayloadV1(
    instanceId: "10000000-0000-4000-8000-000000000001", signingKeyEpoch: 1,
    deviceKeySha256: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(repeating: 1, count: 32)),
    issuedAt: issuedAt, expiresAt: issuedAt + ScriptWorkLimitsV1.lifetimeMilliseconds, entries: [])
  let bytes = try JSONEncoder().encode(payload)
  // The courier must be able to read what this test calls work.
  #expect(try ScriptWorkProtocolV1.decodePayload(bytes) == payload)
  return try JSONSerialization.data(withJSONObject: [
    "schemaVersion": 1,
    "payload": DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(bytes),
    "signature": DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(count: 64)),
  ] as [String: Any])
}

/// A server with one Mac's directories. Every courier is new, so only the disk carries state.
private final class CourierServer: ScriptWorkTransport {
  /// Status 0 means that no answer comes.
  struct Answers {
    var work = 204
    var workBody = Data()
    var status = 204
    /// One for each upload, then 200.
    var runs: [Int] = []
  }

  struct Seen {
    var floors: [UInt64] = []
    var statuses = 0
    var runs: [String] = []
  }

  let sessions = CourierSessions()
  let directory: String
  var resultsDirectory: String { directory + "/results" }
  private let answers = Mutex(Answers())
  private let log = Mutex(Seen())

  init() throws {
    directory = "/private/tmp/brewmdm-script-courier-\(UUID().uuidString)"
    try FileManager.default.createDirectory(
      atPath: directory + "/results", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  deinit { try? FileManager.default.removeItem(atPath: directory) }

  var seen: Seen { log.withLock { $0 } }
  func answer(_ change: (inout Answers) -> Void) { answers.withLock { change(&$0) } }

  func courier(
    enrollment: String = "one", resultsDirectory: String? = nil, resultsOwner: uid_t = geteuid()
  ) -> ScriptWorkCourier {
    ScriptWorkCourier(
      sessionAcquirer: sessions, transport: self, enrollment: enrollment, directory: directory,
      resultsDirectory: resultsDirectory ?? self.resultsDirectory, resultsOwner: resultsOwner)
  }

  /// A result's bytes are its own name. The courier does not look inside.
  func placeResult(_ name: String) throws {
    try Data(name.utf8).write(to: URL(fileURLWithPath: resultsDirectory + "/" + name))
  }

  func placeStatus(floor: UInt64) throws {
    let status = ScriptWorkStatusV1(
      runnerVersion: "1.2.3", trustState: ScriptWorkVocabularyV1.trustStateReady, keyEpoch: 1,
      keyFingerprint: String(repeating: "A", count: 43), pinned: false, issuedAtFloor: floor,
      waiting: [], droppedResults: 0)
    try ScriptWorkProtocolV1.encodeStatus(status).write(
      to: URL(fileURLWithPath: resultsDirectory + "/status.v1.json"))
  }

  func storedWork() -> Data? { FileManager.default.contents(atPath: directory + "/script-work.v1.json") }

  func workInode() -> UInt64? {
    var status = stat()
    return lstat(directory + "/script-work.v1.json", &status) == 0 ? UInt64(status.st_ino) : nil
  }

  func scriptWork(after issuedAtFloor: UInt64, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse {
    log.withLock { $0.floors.append(issuedAtFloor) }
    let (code, body) = answers.withLock { ($0.work, $0.workBody) }
    return try response(code, body: body)
  }

  func scriptRun(_ body: Data, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse {
    log.withLock { $0.runs.append(String(bytes: body, encoding: .utf8) ?? "") }
    return try response(answers.withLock { $0.runs.isEmpty ? 200 : $0.runs.removeFirst() })
  }

  func scriptRunnerStatus(_: Data, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse {
    log.withLock { $0.statuses += 1 }
    return try response(answers.withLock { $0.status })
  }

  private func response(_ code: Int, body: Data = Data()) throws -> AgentHTTPResponse {
    guard code != 0 else { throw AgentHTTPTransportError.transportFailed }
    return AgentHTTPResponse(statusCode: code, retryAfter: nil, body: body)
  }
}

private actor CourierSessions: DeviceSessionAcquiring {
  private(set) var invalidations = 0
  func acquireSession() throws -> DeviceSessionCredential { try .init(bytes: Data(0..<32)) }
  func invalidateSession(rejectedCredential _: DeviceSessionCredential) { invalidations += 1 }
}

private final class CourierURLProtocol: URLProtocol {
  static let captured = Mutex<[URLRequest]>([])
  override static func canInit(with _: URLRequest) -> Bool { true }
  override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    Self.captured.withLock { $0.append(request) }
    guard let url = request.url,
      let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil)
    else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
  }
}
