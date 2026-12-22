import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation

package protocol TapTrustReportTransport: Sendable {
  func tapTrustApplicationReport(body: Data, credential: DeviceSessionCredential) async throws
    -> AgentHTTPResponse
}

extension URLSessionAgentHTTPTransport: TapTrustReportTransport {
  private static let tapTrustReportsPath = "/agent/v1/tap-trust-application-reports"
  // The server's own ingress bound: every row at its longest, and the envelope.
  private static let tapTrustReportBodyLimit = Int(
    (TapTrustLimitsV1.maximumTaps + 4) * (TapOperationLimitsV1.gitRemoteURLUTF8Bytes + 128))

  package func tapTrustApplicationReport(
    body: Data, credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    _ = try TapTrustReportCodecV2.decode(body)
    return try await send(
      body: body,
      bodyLimit: Self.tapTrustReportBodyLimit,
      path: Self.tapTrustReportsPath,
      idempotencyKey: nil,
      credential: credential
    )
  }
}

/// Delivers the latest tap trust report. One report is kept on disk until the
/// server settles it, and the same bytes are sent again after a lost answer, so
/// the server can recognise a replay. The caller's cycle drives every retry.
package struct TapTrustReporter: Sendable {
  /// A refusal such as 400 can be a clock a little ahead of the server's, so it
  /// gets a few more tries before the report is dropped.
  static let refusalLimit = 5

  struct Entry: Codable, Equatable, Sendable {
    /// What the report says, without the time it was observed.
    let fingerprint: String
    /// Nil once the server has accepted or finally refused the report.
    var body: Data?
    var attempts = 0
    var refusals = 0
    var notBefore: Date?
  }

  private static let recordName = "tap-trust-report.v1.json"
  private static let temporaryName = ".tap-trust-report.v1.json.tmp"

  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any TapTrustReportTransport
  private let journal: DarwinAtomicStateFile
  private let retryPolicy: ReportingRetryPolicy
  private let now: @Sendable () -> Date

  package init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any TapTrustReportTransport,
    directory: String = "/private/var/db/brewmdm",
    retryPolicy: ReportingRetryPolicy = ReportingRetryPolicy(),
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.journal = Self.journal(directory)
    self.retryPolicy = retryPolicy
    self.now = now
  }

  private static func journal(_ directory: String) -> DarwinAtomicStateFile {
    // The body is base64 inside JSON.
    DarwinAtomicStateFile(
      directory: directory, name: recordName, temporaryName: temporaryName,
      maximumBytes: Int((TapTrustLimitsV1.maximumTaps + 4) * (TapOperationLimitsV1.gitRemoteURLUTF8Bytes + 128)) * 2
    )
  }

  /// Forgets any report. A policy without tap trust has nothing to report on.
  package static func discard(directory: String = "/private/var/db/brewmdm") {
    try? journal(directory).remove()
  }

  package func deliver(_ report: TapTrustApplicationReportV2) async {
    do {
      let fingerprint = try Self.fingerprint(report)
      let stored = (try? journal.read()).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
      var entry: Entry
      if let stored, stored.fingerprint == fingerprint {
        entry = stored
      } else {
        entry = Entry(fingerprint: fingerprint, body: try TapTrustReportCodecV2.encode(report))
        // A new report does not cancel the wait the server asked for.
        if stored?.body != nil { entry.notBefore = stored?.notBefore }
        try save(entry)
      }
      guard let body = entry.body, isDue(entry) else { return }
      await send(body, &entry)
      try save(entry)
    } catch {
      // Nothing was claimed. The next cycle builds the report again.
      return
    }
  }

  private func isDue(_ entry: Entry) -> Bool {
    guard let notBefore = entry.notBefore else { return true }
    let wait = notBefore.timeIntervalSince(now())
    // A longer wait than the policy ever sets means the clock moved back.
    return wait <= 0 || wait > ReportingRetryPolicy.maximumDelay
  }

  private func send(_ body: Data, _ entry: inout Entry) async {
    do {
      var credential = try await sessionAcquirer.acquireSession()
      var response = try await transport.tapTrustApplicationReport(body: body, credential: credential)
      if response.statusCode == 401 {
        await sessionAcquirer.invalidateSession(rejectedCredential: credential)
        credential = try await sessionAcquirer.acquireSession()
        response = try await transport.tapTrustApplicationReport(body: body, credential: credential)
      }
      settle(response, &entry)
    } catch DeviceSessionAcquisitionError.retryable(let retryAfter) {
      entry.attempts += 1
      entry.notBefore = now().addingTimeInterval(
        retryPolicy.delay(forRetryOrdinal: entry.attempts, deviceSessionRetryAfter: retryAfter))
    } catch {
      backOff(&entry, retryAfter: nil)
    }
  }

  private func settle(_ response: AgentHTTPResponse, _ entry: inout Entry) {
    switch response.statusCode {
    case 200 where Self.isReceipt(response), 409:
      // 409 means this report no longer matches the issued policy or an
      // accepted report. Sending it again cannot change that.
      entry.body = nil
    case 200, 401, 429, 500...:
      backOff(&entry, retryAfter: response.retryAfter)
    default:
      entry.refusals += 1
      if entry.refusals >= Self.refusalLimit {
        entry.body = nil
      } else {
        backOff(&entry, retryAfter: response.retryAfter)
      }
    }
  }

  private func backOff(_ entry: inout Entry, retryAfter: String?) {
    entry.attempts += 1
    entry.notBefore = now().addingTimeInterval(
      retryPolicy.delay(forRetryOrdinal: entry.attempts, retryAfter: retryAfter))
  }

  private func save(_ entry: Entry) throws {
    try journal.replace(JSONEncoder().encode(entry))
  }

  private static func fingerprint(_ report: TapTrustApplicationReportV2) throws -> String {
    let timeless = TapTrustApplicationReportV2(
      instanceId: report.instanceId, deviceId: report.deviceId, policyIdentity: report.policyIdentity,
      observedAt: 0, state: report.state, appliedTaps: report.appliedTaps)
    return SHA256.hash(data: try TapTrustReportCodecV2.encode(timeless))
      .map { String(format: "%02x", $0) }.joined()
  }

  private static func isReceipt(_ response: AgentHTTPResponse) -> Bool {
    guard let value = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
      let status = value["status"] as? String
    else { return false }
    return ["committed", "replayed"].contains(status) && value["receivedAt"] != nil
  }
}
