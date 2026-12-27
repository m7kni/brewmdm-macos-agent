import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import OSLog
import Synchronization

/// Each refresh builds a reporter, but all reporters for this journal share
/// the server's pause. Keep saving new outcomes while delivery waits.
package final class PolicyAcknowledgementBackoff: Sendable {
  private struct State {
    var until: Date?
    var ordinal = 0
  }

  private let state = Mutex(State())

  func isWaiting(at instant: Date) -> Bool {
    state.withLock { value in
      guard let until = value.until else { return false }
      let remaining = until.timeIntervalSince(instant)
      // A longer interval than we can set indicates a clock rollback.
      guard remaining > 0, remaining <= ReportingRetryPolicy.maximumDelay else {
        value.until = nil
        return false
      }
      return true
    }
  }

  func pause(at instant: Date, retryAfter: String?) {
    let policy = ReportingRetryPolicy(now: { instant })
    state.withLock { value in
      value.ordinal += 1
      let delay = policy.delay(forRetryOrdinal: value.ordinal, retryAfter: retryAfter)
      value.until = max(value.until ?? instant, instant.addingTimeInterval(max(1, delay)))
    }
  }

  func succeeded() {
    state.withLock { value in
      if value.until == nil { value.ordinal = 0 }
    }
  }
}

/// Durable, best-effort delivery for an endpoint's policy-application fact.
/// It is deliberately separate from inventory publication: a report failure
/// retains the acknowledgement and never changes the policy transaction.
package protocol PolicyApplicationAcknowledgementJournal: Sendable {
  var backoff: PolicyAcknowledgementBackoff { get }
  func enqueue(_ report: PolicyAcknowledgementReport) async throws -> PolicyAcknowledgementReport?
  func pending() async throws -> [PolicyAcknowledgementReport]
  func markDelivered(acknowledgementID: String) async throws
  func retireStaleDelivery(acknowledgementID: String) async throws
}

package struct PolicyAcknowledgementReport: Equatable, Sendable {
  package let acknowledgement: PolicyApplicationAcknowledgementV1
  package let deliveryID: PolicyDeliveryID?

  package init(_ acknowledgement: PolicyApplicationAcknowledgementV1, deliveryID: PolicyDeliveryID? = nil) {
    self.acknowledgement = acknowledgement
    self.deliveryID = deliveryID
  }

  var isValid: Bool {
    PolicyApplicationAcknowledgementProtocolV1.valid(acknowledgement)
      && (deliveryID == nil || acknowledgement.outcome == .applied)
  }

  func matchesOutcome(of other: Self) -> Bool {
    acknowledgement.effectiveRevision == other.acknowledgement.effectiveRevision
      && acknowledgement.outcome == other.acknowledgement.outcome
      && acknowledgement.reason == other.acknowledgement.reason
      && deliveryID == other.deliveryID
  }
}

package actor InMemoryPolicyApplicationAcknowledgementJournal:
  PolicyApplicationAcknowledgementJournal
{
  package nonisolated let backoff = PolicyAcknowledgementBackoff()
  private var records: [PolicyAcknowledgementEntry] = []

  package init(records: [PolicyApplicationAcknowledgementV1] = []) {
    self.records = records.map { .init(report: .init($0)) }
  }

  package func enqueue(_ report: PolicyAcknowledgementReport) throws -> PolicyAcknowledgementReport? {
    guard report.isValid else { throw PolicyApplicationAcknowledgementDeliveryError.rejected }
    if let existing = records.first(where: { $0.report.matchesOutcome(of: report) }) {
      return existing.delivered ? nil : existing.report
    }
    guard !records.contains(where: { $0.acknowledgement.acknowledgementId == report.acknowledgement.acknowledgementId }) else {
      throw PolicyApplicationAcknowledgementDeliveryError.rejected
    }
    records.append(.init(report: report))
    return report
  }

  package func pending() -> [PolicyAcknowledgementReport] { records.filter { !$0.delivered }.map(\.report) }

  package func markDelivered(acknowledgementID: String) {
    guard let index = records.firstIndex(where: { $0.acknowledgement.acknowledgementId == acknowledgementID }) else { return }
    records[index].delivered = true
  }

  package func retireStaleDelivery(acknowledgementID: String) {
    records.removeAll { $0.isPendingDelivery(acknowledgementID) }
  }
}

struct PolicyAcknowledgementEntry: Codable, Equatable, Sendable {
  let acknowledgement: PolicyApplicationAcknowledgementV1
  var delivered: Bool
  // An omitted key keeps the old canonical on-disk encoding byte-for-byte.
  let deliveryID: PolicyDeliveryID?

  init(report: PolicyAcknowledgementReport) {
    acknowledgement = report.acknowledgement
    deliveryID = report.deliveryID
    delivered = false
  }

  var report: PolicyAcknowledgementReport { .init(acknowledgement, deliveryID: deliveryID) }

  func isPendingDelivery(_ acknowledgementID: String) -> Bool {
    !delivered && deliveryID != nil && acknowledgement.acknowledgementId == acknowledgementID
  }
}

package enum PolicyApplicationAcknowledgementDeliveryError: Error, Equatable, Sendable {
  case unavailable
  case rejected
  case cancelled
}

package enum PolicyApplicationAcknowledgementDeliveryLogEvent: String, Equatable, Sendable {
  case delivered = "acknowledgement-delivered"
  case refused = "acknowledgement-refused"
  case failed = "acknowledgement-failed"
}

package struct PolicyApplicationAcknowledgementReporter: Sendable {
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any PolicyApplicationAcknowledgementTransport
  private let journal: any PolicyApplicationAcknowledgementJournal
  private let now: @Sendable () -> Date
  private let acknowledgementID: @Sendable () -> String
  private let logger: @Sendable (PolicyApplicationAcknowledgementDeliveryLogEvent) -> Void

  package init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any PolicyApplicationAcknowledgementTransport,
    journal: any PolicyApplicationAcknowledgementJournal,
    now: @escaping @Sendable () -> Date = Date.init,
    acknowledgementID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
    logger: @escaping @Sendable (PolicyApplicationAcknowledgementDeliveryLogEvent) -> Void = {
      event in Logger(subsystem: "brewmdm", category: "policy-application-acknowledgement")
        .info("\(event.rawValue, privacy: .public)")
    }
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.journal = journal
    self.now = now
    self.acknowledgementID = acknowledgementID
    self.logger = logger
  }

  package func recordAndDeliver(
    effectiveRevision: UInt64,
    outcome: PolicyApplicationOutcomeV1,
    reason: String?,
    deliveryID: PolicyDeliveryID? = nil
  ) async {
    let queued: PolicyAcknowledgementReport?
    do {
      let acknowledgement = PolicyApplicationAcknowledgementV1(
        acknowledgementId: acknowledgementID(),
        effectiveRevision: effectiveRevision,
        outcome: outcome,
        reason: reason,
        occurredAt: Self.timestamp(now())
      )
      queued = try await journal.enqueue(.init(acknowledgement, deliveryID: deliveryID))
    } catch {
      // A refused journal write must not look like a duplicate: nothing was recorded.
      logger(.failed)
      return
    }
    guard let acknowledgement = queued, !journal.backoff.isWaiting(at: now()) else { return }
    await deliver(acknowledgement)
  }

  /// Call on normal daemon wake/reconnect paths to retry the persisted UUID.
  package func flushPending() async {
    guard let pending = try? await journal.pending() else { return }
    for acknowledgement in pending {
      if Task.isCancelled || journal.backoff.isWaiting(at: now()) { return }
      await deliver(acknowledgement)
    }
  }

  private func deliver(_ report: PolicyAcknowledgementReport) async {
    let acknowledgement = report.acknowledgement
    do {
      let body = try Self.encode(acknowledgement)
      var credential = try await sessionAcquirer.acquireSession()
      try Task.checkCancellation()
      guard !journal.backoff.isWaiting(at: now()) else { return }
      var response = try await transport.policyApplicationAcknowledgement(
        body: body, deliveryID: report.deliveryID, credential: credential
      )
      guard !Task.isCancelled else { throw PolicyApplicationAcknowledgementDeliveryError.cancelled }
      if response.statusCode == 401 {
        await sessionAcquirer.invalidateSession(rejectedCredential: credential)
        credential = try await sessionAcquirer.acquireSession()
        try Task.checkCancellation()
        guard !journal.backoff.isWaiting(at: now()) else { return }
        response = try await transport.policyApplicationAcknowledgement(
          body: body, deliveryID: report.deliveryID, credential: credential
        )
        guard !Task.isCancelled else { throw PolicyApplicationAcknowledgementDeliveryError.cancelled }
      }
      if response.statusCode == 429 || (response.isServerUnavailable && response.retryAfter != nil) {
        journal.backoff.pause(at: now(), retryAfter: response.retryAfter)
        logger(.refused)
        return
      }
      if report.deliveryID != nil, Self.isStaleDeliveryResponse(response) {
        try await journal.retireStaleDelivery(acknowledgementID: acknowledgement.acknowledgementId)
        logger(.refused)
        return
      }
      guard response.statusCode == 200, Self.validReceipt(response.body) else {
        logger(.refused)
        return
      }
      try await journal.markDelivered(acknowledgementID: acknowledgement.acknowledgementId)
      journal.backoff.succeeded()
      logger(.delivered)
    } catch {
      // This is intentionally best effort. The pending durable record is the retry source.
      logger(.failed)
    }
  }

  private static func encode(_ acknowledgement: PolicyApplicationAcknowledgementV1) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let body = try encoder.encode(acknowledgement)
    guard body.count <= Int(PolicyApplicationAcknowledgementLimitsV1.outerIngressBytes),
      try PolicyApplicationAcknowledgementProtocolV1.decode(body) == acknowledgement
    else { throw PolicyApplicationAcknowledgementDeliveryError.rejected }
    return body
  }

  private static func validReceipt(_ body: Data) -> Bool {
    guard body.count <= Int(PolicyApplicationAcknowledgementLimitsV1.outerIngressBytes),
      let value = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      Set(value.keys) == ["status", "receivedAt"],
      let status = value["status"] as? String,
      status == "committed" || status == "replayed",
      let receivedAt = value["receivedAt"] as? String,
      receivedAt.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T.*Z$"#, options: .regularExpression) != nil
    else { return false }
    return true
  }

  private struct DeliveryFailure: Decodable {
    let error: String
    let retryable: Bool
    let cause: String
    let requestId: String
  }

  private static let deliveryFailureShape: String = {
    let string = #""(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*""#
    let space = #"[ \t\r\n]*"#
    let member = "\(string)\(space):\(space)(?:\(string)|false)\(space)"
    return #"\A"# + "\(space)\\{\(space)(?:\(member),\(space)){3}\(member)\\}\(space)" + #"\z"#
  }()

  private static func isStaleDeliveryResponse(_ response: AgentHTTPResponse) -> Bool {
    // A flat object with exactly four members, then decode four required fields.
    // This also rejects repeated keys which a normal JSON decoder can collapse.
    guard response.statusCode == 409, response.contentType == "application/json",
      response.contentEncoding == nil, response.cacheControl == "no-store",
      response.body.count <= Int(PolicyApplicationAcknowledgementLimitsV1.outerIngressBytes),
      let text = String(data: response.body, encoding: .utf8),
      text.range(of: deliveryFailureShape, options: .regularExpression) != nil,
      let failure = try? JSONDecoder().decode(DeliveryFailure.self, from: response.body)
    else { return false }
    return failure.error == "policy-delivery-not-current" && !failure.retryable
      && !failure.cause.isEmpty && !failure.requestId.isEmpty
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
  }
}
