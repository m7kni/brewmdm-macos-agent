import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization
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

  @Test("a lost ready reply retries the same report without another startup")
  func readyReportRecoversWithoutRestart() async {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(
      journal: journal, outcome: .response(200), firstOutcome: .failure
    )
    let clock = RuntimeSurfaceStatusTestClock([300, 400])
    let reporter = makeReporter(journal: journal, transport: transport, now: clock.now)

    await reporter.recordAndDeliver(.surfacesReady)

    let ready = RuntimeSurfaceStatusV1(state: .surfacesReady, reportedAtUnixMilliseconds: 300)
    #expect(await transport.attempts == [ready, ready])
    #expect(await journal.current() == nil)
  }

  @Test("a replacement during a lost ready reply belongs to its own delivery")
  func lostReadyReplyLeavesReplacementAlone() async {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let replacement = RuntimeSurfaceStatusV1(state: .startupRetrying, reportedAtUnixMilliseconds: 301)
    let transport = RuntimeSurfaceStatusTestTransport(
      journal: journal, outcome: .response(200), firstOutcome: .response(503),
      replacementBeforeResponse: replacement
    )
    let reporter = makeReporter(journal: journal, transport: transport, now: { 300 })

    await reporter.recordAndDeliver(.surfacesReady)

    #expect(await transport.attempts.map(\.state) == [.surfacesReady])
    #expect(await journal.current() == replacement)
  }

  @Test("ready is published after the clock is corrected following a future timestamp refusal")
  func readyAfterClockCorrection() async throws {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(
      journal: journal, outcome: .response(200), firstOutcome: .response(400))
    let clock = RuntimeSurfaceStatusTestClock([172_801_000, 1_000])
    let reporter = makeReporter(journal: journal, transport: transport, now: clock.now)

    await reporter.recordAndDeliver(.surfacesReady)

    #expect(await transport.attempts.map(\.reportedAtUnixMilliseconds) == [172_801_000, 1_000])
    #expect(await transport.observedPersistedRecord())
    #expect(await journal.current() == nil)
  }

  @Test("a later clock correction wakes the rejected report without another request during the wait")
  func delayedCorrection() async {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(
      journal: journal, outcome: .response(200), firstOutcome: .response(400))
    let clock = RuntimeSurfaceStatusTestClock([172_801_000, 172_801_000, 1_000])
    let reporter = RuntimeSurfaceStatusReporter(
      sessionAcquirer: RuntimeSurfaceStatusTestSessions(), transport: transport,
      journal: journal, now: clock.now, pause: { #expect(await transport.attempts.count == 1) })

    await reporter.recordAndDeliver(.surfacesReady)
    #expect(await transport.attempts.map(\.reportedAtUnixMilliseconds) == [172_801_000, 1_000])
    #expect(await journal.current() == nil)
  }

  @Test("a clock correction after a refusal just beyond the skew limit restores readiness",
    arguments: [2_000, 600_000])
  func correctionNearSkewLimit(after delay: UInt64) async {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(
      journal: journal, outcome: .response(200), firstOutcome: .response(400))
    let serverTime: UInt64 = 1_000_000
    let refused = serverTime + RuntimeSurfaceStatusProtocolV1.maximumFutureSkewMilliseconds + 1_000
    let corrected = serverTime + delay
    let start = ContinuousClock.now
    let wall = Mutex(refused)
    let reporter = RuntimeSurfaceStatusReporter(
      sessionAcquirer: RuntimeSurfaceStatusTestSessions(), transport: transport,
      journal: journal, now: { wall.withLock { $0 } },
      monotonicNow: { wall.withLock { $0 == refused ? start : start + .milliseconds(delay) } },
      pause: {
        #expect(await transport.attempts.count == 1)
        try wall.withLock { time in
          guard time == refused else { throw CancellationError() }
          time = corrected
        }
      })

    await reporter.recordAndDeliver(.surfacesReady)

    #expect(await transport.attempts.map(\.reportedAtUnixMilliseconds) == [refused, corrected])
    #expect(await transport.observedPersistedRecord())
    #expect(await journal.current() == nil)
  }

  @Test("a clock still in error does not cause repeated HTTP requests", arguments: [true, false])
  func uncorrectedClockDoesNotPollServer(frozen: Bool) async {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(journal: journal, outcome: .response(400))
    let start = ContinuousClock.now
    let elapsed = Mutex<UInt64>(0)
    let stamp: UInt64 = 172_801_000
    let reporter = RuntimeSurfaceStatusReporter(
      sessionAcquirer: RuntimeSurfaceStatusTestSessions(), transport: transport,
      journal: journal, now: { frozen ? stamp : stamp + elapsed.withLock { $0 } },
      monotonicNow: { start + .milliseconds(elapsed.withLock { $0 }) },
      pause: {
        try elapsed.withLock { time in
          guard time < 600_000 else { throw CancellationError() }
          time += 30_000
        }
      })

    await reporter.recordAndDeliver(.surfacesReady)

    #expect(elapsed.withLock { $0 } == 600_000)
    #expect(await transport.attempts.map(\.reportedAtUnixMilliseconds) == [stamp])
    #expect(await journal.current()?.reportedAtUnixMilliseconds == stamp)
  }

  @Test("a report replaced during clock recovery is left to its new writer")
  func replacementDuringCorrection() async throws {
    let journal = InMemoryRuntimeSurfaceStatusJournal()
    let transport = RuntimeSurfaceStatusTestTransport(journal: journal, outcome: .response(400))
    let ready = RuntimeSurfaceStatusV1(state: .surfacesReady, reportedAtUnixMilliseconds: 172_801_000)
    let newer = RuntimeSurfaceStatusV1(state: .startupRetrying, reportedAtUnixMilliseconds: 172_801_001)
    let reporter = RuntimeSurfaceStatusReporter(
      sessionAcquirer: RuntimeSurfaceStatusTestSessions(), transport: transport,
      journal: journal, now: { 172_801_000 }, pause: {
        let stored = await journal.replace(newer, ifCurrent: ready)
        try #require(stored)
      })

    await reporter.recordAndDeliver(.surfacesReady)
    #expect(await transport.attempts == [ready])
    #expect(await journal.current() == newer)
  }

  @Test("ready recovers after a failed journal sync without another daemon start")
  func readyAfterStorageRecovery() async throws {
    let fixture = try RuntimeSurfaceStatusJournalFixture()
    defer { withExtendedLifetime(fixture) {} }
    let pauses = Mutex(0)
    let failOnce = Mutex(true)
    let journal = fixture.makeJournal { fd in
      let fail = failOnce.withLock { value in
        defer { value = false }
        return value
      }
      if fail { return -1 }
      return fsync(fd)
    }
    let transport = RuntimeSurfaceStatusTestTransport(journal: journal, outcome: .response(200))
    let reporter = RuntimeSurfaceStatusReporter(
      sessionAcquirer: RuntimeSurfaceStatusTestSessions(), transport: transport,
      journal: journal, now: { 1_000 }, pause: {
        let count = pauses.withLock { value in
          value += 1
          return value
        }
        try #require(count == 1)
        // A failed post-rename sync leaves the new record visible to readers.
        let visible = try await journal.current()
        #expect(visible == RuntimeSurfaceStatusV1(state: .surfacesReady, reportedAtUnixMilliseconds: 1_000))
      })

    await reporter.recordAndDeliver(.surfacesReady)

    #expect(!failOnce.withLock { $0 })
    #expect(pauses.withLock { $0 } == 1)
    #expect(await transport.attempts.map(\.state) == [.surfacesReady])
    #expect(await transport.observedPersistedRecord())
    #expect(try await journal.current() == nil)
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

  func replace(_: RuntimeSurfaceStatusV1, ifCurrent _: RuntimeSurfaceStatusV1?) -> Bool {
    didReplace = true
    return true
  }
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
  private let firstOutcome: RuntimeSurfaceStatusTestOutcome?
  private(set) var attempts: [RuntimeSurfaceStatusV1] = []
  private let replacementBeforeResponse: RuntimeSurfaceStatusV1?
  private var sawPersistedRecord = false

  init(
    journal: any RuntimeSurfaceStatusJournal,
    outcome: RuntimeSurfaceStatusTestOutcome,
    firstOutcome: RuntimeSurfaceStatusTestOutcome? = nil,
    replacementBeforeResponse: RuntimeSurfaceStatusV1? = nil
  ) {
    self.journal = journal
    self.outcome = outcome
    self.firstOutcome = firstOutcome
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
      #expect(try await journal.replace(replacementBeforeResponse, ifCurrent: delivered))
    }
    attempts.append(delivered)
    let answer = attempts.count == 1 ? (firstOutcome ?? outcome) : outcome
    switch answer {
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
