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
    body _: Data, credential _: DeviceSessionCredential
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
