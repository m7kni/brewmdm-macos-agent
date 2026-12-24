import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

/// The one-record journal is the endpoint's durable retry source. A late
/// writer or acknowledgement must leave a newer publication alone.
package protocol RuntimeSurfaceStatusJournal: Sendable {
  func replace(_ value: RuntimeSurfaceStatusV1, ifCurrent prior: RuntimeSurfaceStatusV1?) async throws -> Bool
  func current() async throws -> RuntimeSurfaceStatusV1?
  func clear(ifCurrent value: RuntimeSurfaceStatusV1) async throws
}

package actor InMemoryRuntimeSurfaceStatusJournal: RuntimeSurfaceStatusJournal {
  private var value: RuntimeSurfaceStatusV1?
  package init(value: RuntimeSurfaceStatusV1? = nil) { self.value = value }
  package func replace(_ value: RuntimeSurfaceStatusV1, ifCurrent prior: RuntimeSurfaceStatusV1?) -> Bool {
    guard self.value == prior || self.value == value else { return false }
    self.value = value
    return true
  }
  package func current() -> RuntimeSurfaceStatusV1? { value }
  package func clear(ifCurrent value: RuntimeSurfaceStatusV1) { if self.value == value { self.value = nil } }
}

package enum RuntimeSurfaceStatusReporterError: Error, Equatable, Sendable { case unavailable, rejected, cancelled }

private typealias RecoveryPause = @Sendable () async throws -> Void

// A retry always uses the same prior record and candidate, even if rename
// succeeded but synchronising the directory failed.
private func withStorageRecovery<T>(
  _ pause: RecoveryPause?, operation: () async throws -> T
) async throws -> T {
  while true {
    try Task.checkCancellation()
    do {
      return try await operation()
    } catch RuntimeSurfaceStatusReporterError.unavailable {
      guard let pause else { throw RuntimeSurfaceStatusReporterError.unavailable }
      try await pause()
    }
  }
}

/// Persists a monotonic status without requiring a live transport. Startup
/// recovery uses this before every retry sleep; the next usable session flushes
/// the same durable record.
@discardableResult
package func recordRuntimeSurfaceStatus(
  _ state: RuntimeSurfaceStatusStateV1,
  journal: any RuntimeSurfaceStatusJournal,
  now: @Sendable () -> UInt64,
  pause: (@Sendable () async throws -> Void)? = nil
) async -> RuntimeSurfaceStatusV1? {
  let prior: RuntimeSurfaceStatusV1?
  do {
    prior = try await withStorageRecovery(pause) { try await journal.current() }
  } catch {
    // A fresh clock value cannot be proven monotonic against an unreadable
    // durable record, so preserve that record and refuse the replacement.
    return nil
  }
  let timestamp = max(now(), (prior?.reportedAtUnixMilliseconds ?? 0) &+ 1)
  let value = RuntimeSurfaceStatusV1(
    state: state,
    reportedAtUnixMilliseconds: timestamp
  )
  do {
    let stored = try await withStorageRecovery(pause) {
      try await journal.replace(value, ifCurrent: prior)
    }
    return stored ? value : nil
  } catch { return nil }
}

package struct RuntimeSurfaceStatusReporter: Sendable {
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport
  private let journal: any RuntimeSurfaceStatusJournal
  private let now: @Sendable () -> UInt64
  private let monotonicNow: @Sendable () -> ContinuousClock.Instant
  private let pause: RecoveryPause

  package init(
    sessionAcquirer: any DeviceSessionAcquiring, transport: any AgentHTTPTransport,
    journal: any RuntimeSurfaceStatusJournal, now: @escaping @Sendable () -> UInt64,
    monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(30)) }
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.journal = journal
    self.now = now
    self.monotonicNow = monotonicNow
    self.pause = pause
  }

  /// Records monotonic Unix milliseconds before delivery. This protects the
  /// current projection against wall-clock rollback and equal-time transitions.
  package func recordAndDeliver(_ state: RuntimeSurfaceStatusStateV1) async {
    guard let value = await recordRuntimeSurfaceStatus(
      state, journal: journal, now: now, pause: state == .surfacesReady ? pause : nil
    ) else { return }
    // Startup has its own retry cycle. Once ready, no later startup flush is scheduled.
    await deliver(value, retry: state == .surfacesReady)
  }

  package func flushPending() async {
    guard let value = try? await journal.current(), !Task.isCancelled else { return }
    await deliver(value, retry: false)
  }

  // Compare the two clocks so time spent awaiting a response, sleeping or
  // waiting for the next check cannot hide a backwards wall-clock adjustment.
  private func corrected(
    _ value: RuntimeSurfaceStatusV1, since recordedAt: ContinuousClock.Instant
  ) async throws -> RuntimeSurfaceStatusV1? {
    while !Task.isCancelled {
      let current = try await withStorageRecovery(pause) { try await journal.current() }
      guard current == value else { return nil }
      let elapsed = recordedAt.duration(to: monotonicNow())
      let time = now()
      let wallElapsed = Duration.milliseconds(time) - .milliseconds(value.reportedAtUnixMilliseconds)
      // Ignore small sampling differences between the two readings. Until the
      // clock changes, check locally without sending the refused report again.
      if time > 0, wallElapsed != .zero, elapsed - wallElapsed >= .seconds(1) {
        let replacement = RuntimeSurfaceStatusV1(state: value.state, reportedAtUnixMilliseconds: time)
        let stored = try await withStorageRecovery(pause) {
          try await journal.replace(replacement, ifCurrent: value)
        }
        return stored ? replacement : nil
      }
      try await pause()
    }
    return nil
  }

  private func encoded(_ value: RuntimeSurfaceStatusV1) -> Data? {
    guard let body = try? JSONEncoder().encode(value),
      body.count <= RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes,
      (try? RuntimeSurfaceStatusProtocolV1.decode(body)) == value else { return nil }
    return body
  }

  private func deliver(_ initial: RuntimeSurfaceStatusV1, retry: Bool) async {
    var recordedAt = monotonicNow()
    var value = initial
    guard var body = encoded(value) else { return }
    let storagePause = retry ? pause : nil
    let policy = ReportingRetryPolicy()
    var ordinal = 1
    var refreshed = false
    while !Task.isCancelled {
      let delay: TimeInterval
      do {
        let current = try await withStorageRecovery(storagePause) { try await journal.current() }
        guard current == value else { return }
        let credential = try await sessionAcquirer.acquireSession()
        try Task.checkCancellation()
        let response = try await transport.runtimeSurfaceStatus(body: body, credential: credential)
        if response.statusCode == 200 {
          try await withStorageRecovery(storagePause) { try await journal.clear(ifCurrent: value) }
          return
        }
        if response.statusCode == 400, retry {
          guard let replacement = try await corrected(value, since: recordedAt),
            let data = encoded(replacement) else { return }
          recordedAt = monotonicNow()
          value = replacement
          body = data
          continue
        }
        if response.statusCode == 401 {
          await sessionAcquirer.invalidateSession(rejectedCredential: credential)
          guard retry, !refreshed else { return }
          refreshed = true
          continue
        }
        guard response.isTemporarilyUnavailable else { return }
        delay = policy.delay(forRetryOrdinal: ordinal, retryAfter: response.retryAfter)
      } catch DeviceSessionAcquisitionError.retryable(let hint) {
        delay = policy.delay(forRetryOrdinal: ordinal, deviceSessionRetryAfter: hint)
      } catch AgentHTTPTransportError.transportFailed {
        delay = policy.delay(forRetryOrdinal: ordinal, retryAfter: nil)
      } catch { return }
      guard retry else { return }
      do {
        let current = try await withStorageRecovery(pause) { try await journal.current() }
        guard current == value else { return }
        try await Task.sleep(for: .seconds(max(1, delay)))
      } catch { return }
      ordinal += 1
    }
  }
}
