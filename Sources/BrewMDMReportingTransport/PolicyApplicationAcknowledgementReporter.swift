import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import OSLog

/// Durable, best-effort delivery for an endpoint's policy-application fact.
/// It is deliberately separate from inventory publication: a report failure
/// retains the acknowledgement and never changes the policy transaction.
package protocol PolicyApplicationAcknowledgementJournal: Sendable {
  func enqueue(_ acknowledgement: PolicyApplicationAcknowledgementV1) async throws
    -> PolicyApplicationAcknowledgementV1?
  func pending() async throws -> [PolicyApplicationAcknowledgementV1]
  func markDelivered(acknowledgementID: String) async throws
}

package actor InMemoryPolicyApplicationAcknowledgementJournal:
  PolicyApplicationAcknowledgementJournal
{
  private var records: [PolicyAcknowledgementEntry] = []

  package init(records: [PolicyApplicationAcknowledgementV1] = []) {
    self.records = records.map { .init(acknowledgement: $0, delivered: false) }
  }

  package func enqueue(
    _ acknowledgement: PolicyApplicationAcknowledgementV1
  ) -> PolicyApplicationAcknowledgementV1? {
    if let existing = records.first(where: {
      $0.acknowledgement.effectiveRevision == acknowledgement.effectiveRevision
        && $0.acknowledgement.outcome == acknowledgement.outcome && $0.acknowledgement.reason == acknowledgement.reason
    }) {
      return existing.delivered ? nil : existing.acknowledgement
    }
    records.append(.init(acknowledgement: acknowledgement, delivered: false))
    return acknowledgement
  }

  package func pending() -> [PolicyApplicationAcknowledgementV1] { records.filter { !$0.delivered }.map(\.acknowledgement) }

  package func markDelivered(acknowledgementID: String) {
    guard let index = records.firstIndex(where: { $0.acknowledgement.acknowledgementId == acknowledgementID }) else { return }
    records[index].delivered = true
  }
}

struct PolicyAcknowledgementEntry: Codable, Equatable, Sendable {
  let acknowledgement: PolicyApplicationAcknowledgementV1
  var delivered: Bool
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
    reason: String?
  ) async {
    let queued: PolicyApplicationAcknowledgementV1?
    do {
      queued = try await journal.enqueue(
        PolicyApplicationAcknowledgementV1(
          acknowledgementId: acknowledgementID(),
          effectiveRevision: effectiveRevision,
          outcome: outcome,
          reason: reason,
          occurredAt: Self.timestamp(now())
        )
      )
    } catch {
      // A refused journal write must not look like a duplicate: nothing was recorded.
      logger(.failed)
      return
    }
    guard let acknowledgement = queued else { return }
    await deliver(acknowledgement)
  }

  /// Call on normal daemon wake/reconnect paths to retry the persisted UUID.
  package func flushPending() async {
    guard let pending = try? await journal.pending() else { return }
    for acknowledgement in pending {
      if Task.isCancelled { return }
      await deliver(acknowledgement)
    }
  }

  private func deliver(_ acknowledgement: PolicyApplicationAcknowledgementV1) async {
    do {
      let body = try Self.encode(acknowledgement)
      let credential = try await sessionAcquirer.acquireSession()
      let response = try await transport.policyApplicationAcknowledgement(
        body: body, credential: credential
      )
      guard response.statusCode == 200, Self.validReceipt(response.body) else {
        logger(.refused)
        return
      }
      try await journal.markDelivered(acknowledgementID: acknowledgement.acknowledgementId)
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

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
  }
}
