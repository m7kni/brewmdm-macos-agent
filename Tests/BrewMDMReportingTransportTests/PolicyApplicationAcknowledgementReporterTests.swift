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

  @Test("an acknowledgement retries a rejected session once", arguments: [true, false])
  func retriesUnauthorizedOnce(acceptsRefreshedSession: Bool) async throws {
    let journal = InMemoryPolicyApplicationAcknowledgementJournal()
    let sessions = try ReportingSessionCacheFixture()
    let unauthorized = AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
    let transport = AcknowledgementRetryTransport(
      responses: [unauthorized, acceptsRefreshedSession ? Self.validReceipt : unauthorized])
    let delivery = try #require(PolicyDeliveryID(wireValue: "b0000000-0000-4000-8000-000000000001"))
    let reporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: sessions, transport: transport, journal: journal)

    await reporter.recordAndDeliver(effectiveRevision: 11, outcome: .applied, reason: nil, deliveryID: delivery)

    let requests = await transport.requests
    #expect(requests.count == 2, "Expected one acknowledgement retry after HTTP 401")
    #expect(await sessions.invalidationCount == 1)
    let first = try #require(requests.first)
    #expect(first.credential === sessions.initial)
    let retry = try #require(requests.dropFirst().first)
    #expect(retry.credential === sessions.refreshed)
    #expect(retry.body == first.body)
    #expect(requests.map(\.deliveryID) == [delivery, delivery])
    let pending = await journal.pending()
    if acceptsRefreshedSession {
      #expect(pending.isEmpty)
    } else {
      let acknowledgement = try PolicyApplicationAcknowledgementProtocolV1.decode(first.body)
      #expect(pending == [.init(acknowledgement, deliveryID: delivery)])
    }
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

private actor AcknowledgementRetryTransport: PolicyApplicationAcknowledgementTransport {
  struct Request: Sendable {
    let body: Data
    let deliveryID: PolicyDeliveryID?
    let credential: DeviceSessionCredential
  }

  private let responses: [AgentHTTPResponse]
  private(set) var requests: [Request] = []

  init(responses: [AgentHTTPResponse]) { self.responses = responses }

  func policyApplicationAcknowledgement(
    body: Data, deliveryID: PolicyDeliveryID?, credential: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    requests.append(.init(body: body, deliveryID: deliveryID, credential: credential))
    guard requests.count <= responses.count else { throw AgentHTTPTransportError.transportFailed }
    return responses[requests.count - 1]
  }
}

// Match custody's conditional invalidation: rejecting a different object must not refresh the cache.
actor ReportingSessionCacheFixture: DeviceSessionAcquiring {
  let initial: DeviceSessionCredential
  let refreshed: DeviceSessionCredential
  private var active: DeviceSessionCredential
  private(set) var acquisitionCount = 0
  private(set) var invalidationCount = 0

  init() throws {
    let initial = try DeviceSessionCredential(bytes: Data(repeating: 1, count: 32))
    self.initial = initial
    self.active = initial
    self.refreshed = try DeviceSessionCredential(bytes: Data(repeating: 2, count: 32))
  }

  func acquireSession() -> DeviceSessionCredential {
    acquisitionCount += 1
    return active
  }

  func invalidateSession(rejectedCredential: DeviceSessionCredential) async {
    invalidationCount += 1
    if active === rejectedCredential { active = refreshed }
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
