import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

/// The one-record journal is the endpoint's durable retry source. A state is
/// replaced only after the service acknowledges the exact current record.
package protocol RuntimeSurfaceStatusJournal: Sendable {
  func replace(_ value: RuntimeSurfaceStatusV1) async throws
  func current() async throws -> RuntimeSurfaceStatusV1?
  func clear(ifCurrent value: RuntimeSurfaceStatusV1) async throws
}

package actor InMemoryRuntimeSurfaceStatusJournal: RuntimeSurfaceStatusJournal {
  private var value: RuntimeSurfaceStatusV1?
  package init(value: RuntimeSurfaceStatusV1? = nil) { self.value = value }
  package func replace(_ value: RuntimeSurfaceStatusV1) { self.value = value }
  package func current() -> RuntimeSurfaceStatusV1? { value }
  package func clear(ifCurrent value: RuntimeSurfaceStatusV1) { if self.value == value { self.value = nil } }
}

package enum RuntimeSurfaceStatusReporterError: Error, Equatable, Sendable { case unavailable, rejected, cancelled }

/// Persists a monotonic status without requiring a live transport. Startup
/// recovery uses this before every retry sleep; the next usable session flushes
/// the same durable record.
@discardableResult
package func recordRuntimeSurfaceStatus(
  _ state: RuntimeSurfaceStatusStateV1,
  journal: any RuntimeSurfaceStatusJournal,
  now: @Sendable () -> UInt64
) async -> RuntimeSurfaceStatusV1? {
  let prior: RuntimeSurfaceStatusV1?
  do {
    prior = try await journal.current()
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
    try await journal.replace(value)
    return value
  } catch { return nil }
}

package struct RuntimeSurfaceStatusReporter: Sendable {
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport
  private let journal: any RuntimeSurfaceStatusJournal
  private let now: @Sendable () -> UInt64

  package init(sessionAcquirer: any DeviceSessionAcquiring, transport: any AgentHTTPTransport, journal: any RuntimeSurfaceStatusJournal, now: @escaping @Sendable () -> UInt64) {
    self.sessionAcquirer = sessionAcquirer; self.transport = transport; self.journal = journal; self.now = now
  }

  /// Records monotonic Unix milliseconds before delivery. This protects the
  /// current projection against wall-clock rollback and equal-time transitions.
  package func recordAndDeliver(_ state: RuntimeSurfaceStatusStateV1) async {
    guard let value = await recordRuntimeSurfaceStatus(state, journal: journal, now: now) else { return }
    // Startup has its own retry cycle. Once ready, no later startup flush is scheduled.
    await deliver(value, retry: state == .surfacesReady)
  }

  package func flushPending() async {
    guard let value = try? await journal.current(), !Task.isCancelled else { return }
    await deliver(value, retry: false)
  }

  private func deliver(_ value: RuntimeSurfaceStatusV1, retry: Bool) async {
    guard let body = try? JSONEncoder().encode(value),
      body.count <= RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes,
      (try? RuntimeSurfaceStatusProtocolV1.decode(body)) == value else { return }
    let policy = ReportingRetryPolicy()
    var ordinal = 1
    var refreshed = false
    while !Task.isCancelled, (try? await journal.current()) == value {
      let delay: TimeInterval
      do {
        let credential = try await sessionAcquirer.acquireSession()
        try Task.checkCancellation()
        let response = try await transport.runtimeSurfaceStatus(body: body, credential: credential)
        if response.statusCode == 200 {
          try await journal.clear(ifCurrent: value)
          return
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
      guard retry, (try? await journal.current()) == value else { return }
      do {
        try await Task.sleep(for: .seconds(max(1, delay)))
      } catch { return }
      ordinal += 1
    }
  }
}
