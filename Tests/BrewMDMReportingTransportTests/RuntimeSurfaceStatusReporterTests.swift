import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Runtime surface status reporter")
struct RuntimeSurfaceStatusReporterTests {
  @Test("a status is durable before delivery starts")
  func recordsBeforeDelivery() async throws {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(
      journal: journal,
      outcome: .response(503)
    )
    let reporter = makeReporter(journal: journal, transport: transport, now: { 100 })

    await reporter.recordAndDeliver(.startupRetrying)

    #expect(await transport.observedPersistedRecord())
    #expect(
      await journal.current()
        == RuntimeSurfaceStatusV1(
          state: .startupRetrying,
          reportedAtUnixMilliseconds: 100
        )
    )
  }

  @Test(
    "failed delivery and every non-200 response retain the pending record",
    arguments: [
      RuntimeSurfaceStatusTestOutcome.failure,
      .response(199),
      .response(201),
      .response(503),
    ])
  fileprivate func unsuccessfulDeliveryRetainsRecord(
    _ outcome: RuntimeSurfaceStatusTestOutcome
  ) async throws {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(journal: journal, outcome: outcome)
    let reporter = makeReporter(journal: journal, transport: transport, now: { 200 })

    await reporter.recordAndDeliver(.startupRetrying)

    #expect(
      await journal.current()
        == RuntimeSurfaceStatusV1(
          state: .startupRetrying,
          reportedAtUnixMilliseconds: 200
        )
    )
  }

  @Test("exactly 200 clears the delivered record")
  func exactSuccessClearsRecord() async throws {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(
      journal: journal,
      outcome: .response(200)
    )
    let reporter = makeReporter(journal: journal, transport: transport, now: { 300 })

    await reporter.recordAndDeliver(.surfacesReady)

    #expect(await transport.observedPersistedRecord())
    #expect(await journal.current() == nil)
  }

  @Test("a stale successful delivery cannot erase its in-flight replacement")
  func staleClearPreservesReplacement() async throws {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let replacement = RuntimeSurfaceStatusV1(
      state: .surfacesReady,
      reportedAtUnixMilliseconds: 401
    )
    let transport = RuntimeSurfaceStatusTestTransport(
      journal: journal,
      outcome: .response(200),
      replacementBeforeResponse: replacement
    )
    let reporter = makeReporter(journal: journal, transport: transport, now: { 400 })

    await reporter.recordAndDeliver(.startupRetrying)

    #expect(await transport.observedPersistedRecord())
    #expect(await journal.current() == replacement)
  }

  @Test("equal and rolled-back clocks still produce increasing timestamps")
  func timestampsRemainMonotonic() async throws {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let clock = RuntimeSurfaceStatusTestClock([500, 500, 20])

    await recordRuntimeSurfaceStatus(.startupRetrying, journal: journal, now: clock.now)
    #expect(await journal.current()?.reportedAtUnixMilliseconds == 500)

    await recordRuntimeSurfaceStatus(.surfacesReady, journal: journal, now: clock.now)
    #expect(await journal.current()?.reportedAtUnixMilliseconds == 501)

    await recordRuntimeSurfaceStatus(.startupRetrying, journal: journal, now: clock.now)
    #expect(await journal.current()?.reportedAtUnixMilliseconds == 502)
  }

  @Test("an unreadable prior record refuses a replacement with an unproven timestamp")
  func unreadablePriorRecordFailsClosed() async {
    let journal = UnreadableRuntimeSurfaceStatusJournal()

    await recordRuntimeSurfaceStatus(.surfacesReady, journal: journal, now: { 600 })

    #expect(!(await journal.didReplace))
  }

  private func makeReporter(
    journal: any RuntimeSurfaceStatusJournal,
    transport: any AgentHTTPTransport,
    now: @escaping @Sendable () -> UInt64
  ) -> RuntimeSurfaceStatusReporter {
    RuntimeSurfaceStatusReporter(
      sessionAcquirer: RuntimeSurfaceStatusTestSessions(),
      transport: transport,
      journal: journal,
      now: now
    )
  }
}

private actor UnreadableRuntimeSurfaceStatusJournal: RuntimeSurfaceStatusJournal {
  private(set) var didReplace = false

  func replace(_: RuntimeSurfaceStatusV1) { didReplace = true }
  func current() throws -> RuntimeSurfaceStatusV1? { throw RuntimeSurfaceStatusReporterError.unavailable }
  func clear(ifCurrent _: RuntimeSurfaceStatusV1) {}
}

private enum RuntimeSurfaceStatusTestOutcome: Sendable {
  case response(Int)
  case failure
}

private struct RuntimeSurfaceStatusTestSessions: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential {
    try DeviceSessionCredential(bytes: Data(0..<32))
  }
}

private actor RuntimeSurfaceStatusTestTransport: AgentHTTPTransport {
  private let journal: any RuntimeSurfaceStatusJournal
  private let outcome: RuntimeSurfaceStatusTestOutcome
  private let replacementBeforeResponse: RuntimeSurfaceStatusV1?
  private var sawPersistedRecord = false

  init(
    journal: any RuntimeSurfaceStatusJournal,
    outcome: RuntimeSurfaceStatusTestOutcome,
    replacementBeforeResponse: RuntimeSurfaceStatusV1? = nil
  ) {
    self.journal = journal
    self.outcome = outcome
    self.replacementBeforeResponse = replacementBeforeResponse
  }

  func challenge(body _: Data) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  func session(body _: Data, idempotencyKey _: String) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  func inventory(
    body _: Data,
    credential _: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  func runtimeSurfaceStatus(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    let delivered = try RuntimeSurfaceStatusProtocolV1.decode(body)
    sawPersistedRecord = try await journal.current() == delivered
    if let replacementBeforeResponse {
      try await journal.replace(replacementBeforeResponse)
    }
    switch outcome {
    case .response(let statusCode):
      return AgentHTTPResponse(statusCode: statusCode, retryAfter: nil, body: Data())
    case .failure:
      throw AgentHTTPTransportError.transportFailed
    }
  }

  func observedPersistedRecord() -> Bool {
    sawPersistedRecord
  }
}

private final class RuntimeSurfaceStatusTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [UInt64]

  init(_ values: [UInt64]) {
    self.values = values
  }

  func now() -> UInt64 {
    lock.withLock { values.removeFirst() }
  }
}
