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
package func recordRuntimeSurfaceStatus(
  _ state: RuntimeSurfaceStatusStateV1,
  journal: any RuntimeSurfaceStatusJournal,
  now: @Sendable () -> UInt64
) async {
  let prior: RuntimeSurfaceStatusV1?
  do {
    prior = try await journal.current()
  } catch {
    // A fresh clock value cannot be proven monotonic against an unreadable
    // durable record, so preserve that record and refuse the replacement.
    return
  }
  let timestamp = max(now(), (prior?.reportedAtUnixMilliseconds ?? 0) &+ 1)
  let value = RuntimeSurfaceStatusV1(
    state: state,
    reportedAtUnixMilliseconds: timestamp
  )
  try? await journal.replace(value)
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
    await recordRuntimeSurfaceStatus(state, journal: journal, now: now)
    await flushPending()
  }

  package func flushPending() async {
    guard let value = try? await journal.current(), !Task.isCancelled else { return }
    do {
      let body = try JSONEncoder().encode(value)
      guard body.count <= RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes,
        try RuntimeSurfaceStatusProtocolV1.decode(body) == value else { return }
      let credential = try await sessionAcquirer.acquireSession()
      let response = try await transport.runtimeSurfaceStatus(body: body, credential: credential)
      guard response.statusCode == 200 else { return }
      try await journal.clear(ifCurrent: value)
    } catch { return }
  }
}
