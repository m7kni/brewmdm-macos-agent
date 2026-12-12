import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Policy application acknowledgement reporter")
struct PolicyApplicationAcknowledgementReporterTests {
  @Test("delivery logs delivered, refused, and failed outcomes with closed events")
  func logsDeliveryOutcomesWithoutChangingBestEffortDelivery() async throws {
    let logger = AcknowledgementLogRecorder()
    let deliveredJournal = InMemoryPolicyApplicationAcknowledgementJournal()
    let refusedJournal = InMemoryPolicyApplicationAcknowledgementJournal()
    let failedJournal = InMemoryPolicyApplicationAcknowledgementJournal()

    let delivered = makeReporter(
      journal: deliveredJournal,
      response: .success(Self.validReceipt),
      logger: logger
    )
    let refused = makeReporter(
      journal: refusedJournal,
      response: .success(AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())),
      logger: logger
    )
    let failed = makeReporter(
      journal: failedJournal,
      response: .failure(AgentHTTPTransportError.transportFailed),
      logger: logger
    )

    await delivered.recordAndDeliver(effectiveRevision: 1, outcome: .applied, reason: nil)
    await refused.recordAndDeliver(effectiveRevision: 2, outcome: .refused, reason: "rollback")
    await failed.recordAndDeliver(effectiveRevision: 3, outcome: .failed, reason: "persistence-failure")

    #expect(logger.events == [.delivered, .refused, .failed])
    #expect(await deliveredJournal.pending().isEmpty)
    #expect((await refusedJournal.pending()).count == 1)
    #expect((await failedJournal.pending()).count == 1)
  }

  @Test("defaulted logger preserves existing reporter construction")
  func defaultedLoggerNeedsNoCallerArgument() async {
    let journal = InMemoryPolicyApplicationAcknowledgementJournal()
    let reporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: AcknowledgementSessionAcquirer(),
      transport: AcknowledgementTransport(response: .success(Self.validReceipt)),
      journal: journal
    )

    await reporter.recordAndDeliver(effectiveRevision: 4, outcome: .applied, reason: nil)

    #expect(await journal.pending().isEmpty)
  }

  @Test func sameRevisionDeduplicatesPerDeliveryInMemory() async throws {
    let journal = InMemoryPolicyApplicationAcknowledgementJournal()
    let first = try #require(PolicyDeliveryID(wireValue: "b0000000-0000-4000-8000-000000000001"))
    let current = try #require(PolicyDeliveryID(wireValue: "b0000000-0000-4000-8000-000000000002"))
    let legacy = Self.report(suffix: 1, delivery: nil)
    let old = Self.report(suffix: 2, delivery: first)
    let new = Self.report(suffix: 3, delivery: current)
    #expect(try await journal.enqueue(legacy) == legacy)
    #expect(try await journal.enqueue(old) == old)
    await journal.markDelivered(acknowledgementID: old.acknowledgement.acknowledgementId)
    #expect(try await journal.enqueue(Self.report(suffix: 4, delivery: first)) == nil)
    #expect(try await journal.enqueue(new) == new)
    #expect(try await journal.enqueue(Self.report(suffix: 5, delivery: current)) == new)
    #expect(await journal.pending() == [legacy, new])
  }

  private static func report(suffix: Int, delivery: PolicyDeliveryID?) -> PolicyAcknowledgementReport {
    .init(PolicyApplicationAcknowledgementV1(
      acknowledgementId: "123e4567-e89b-42d3-a456-42661417400\(suffix)",
      effectiveRevision: 11, outcome: .applied, reason: nil, occurredAt: "2026-08-03T10:40:00.000Z"
    ), deliveryID: delivery)
  }

  private static let validReceipt = AgentHTTPResponse(
    statusCode: 200,
    retryAfter: nil,
    body: Data(#"{"status":"committed","receivedAt":"2026-08-14T10:40:00Z"}"#.utf8)
  )

  private func makeReporter(
    journal: any PolicyApplicationAcknowledgementJournal,
    response: Result<AgentHTTPResponse, AgentHTTPTransportError>,
    logger: AcknowledgementLogRecorder
  ) -> PolicyApplicationAcknowledgementReporter {
    PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: AcknowledgementSessionAcquirer(),
      transport: AcknowledgementTransport(response: response),
      journal: journal,
      logger: { logger.record($0) }
    )
  }
}

private struct AcknowledgementSessionAcquirer: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential {
    try DeviceSessionCredential(bytes: Data(0 ..< 32))
  }
}

private struct AcknowledgementTransport: PolicyApplicationAcknowledgementTransport {
  let response: Result<AgentHTTPResponse, AgentHTTPTransportError>

  func policyApplicationAcknowledgement(
    body _: Data, deliveryID _: PolicyDeliveryID?, credential _: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    try response.get()
  }
}

private final class AcknowledgementLogRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [PolicyApplicationAcknowledgementDeliveryLogEvent] = []

  var events: [PolicyApplicationAcknowledgementDeliveryLogEvent] {
    lock.withLock { stored }
  }

  func record(_ event: PolicyApplicationAcknowledgementDeliveryLogEvent) {
    lock.withLock { stored.append(event) }
  }
}
