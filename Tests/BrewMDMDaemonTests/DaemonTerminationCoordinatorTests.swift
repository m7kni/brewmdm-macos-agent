import Foundation
import Testing

import BrewMDMReportingTransport

@testable import BrewMDMDaemon
@testable import BrewMDMDaemonExecutable

@Suite("Daemon termination coordinator")
struct DaemonTerminationCoordinatorTests {
  @Test(
    "shutdown completes after socket cleanup while a cancelled daemon runtime stays suspended",
    .timeLimit(.minutes(5))
  )
  func terminationWaitsForObservationCleanup() async throws {
    let path = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent(UUID().uuidString).path
    try await terminateRuntime(at: path)
    #expect(!FileManager.default.fileExists(atPath: path))
    try await terminateRuntime(at: path)
    #expect(!FileManager.default.fileExists(atPath: path))
  }

  private func terminateRuntime(at path: String) async throws {
    let events = TerminationEventLog()
    let observationTermination = DaemonObservationRuntimeTermination()
    let blockedDaemon = DaemonRuntimeBlocker()
    let observationSuspended = DaemonTestSignal()
    let observationCancelled = DaemonTestSignal()
    let observationCleanup = DaemonRuntimeBlocker()
    let socket = try BrewCommandObservationSocket(path: path)
    defer { socket.close() }
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { socket.makeReceiver() },
      recorder: BrewCommandTelemetryRecorder.userOrigin(
        directory: URL(fileURLWithPath: NSTemporaryDirectory())
      ),
      status: .available,
      report: { _ in nil },
      // Ignores cancellation until released, so cleanup is still owed when
      // the test looks for an early completion.
      sleep: { _ in
        await withTaskCancellationHandler {
          observationSuspended.send()
          await observationCleanup.wait()
        } onCancel: {
          observationCancelled.send()
        }
      }
    )
    await observationTermination.start { await runtime.run() }
    let daemonRuntime = Task { await blockedDaemon.wait() }
    await blockedDaemon.waitUntilEntered()
    await observationSuspended.wait()
    #expect(FileManager.default.fileExists(atPath: path))

    let terminationFinished = receiveTerminationTwice(
      cancelRuntime: {
        events.record(
          FileManager.default.fileExists(atPath: path)
            ? "runtime cancelled" : "runtime cancelled after socket removal"
        )
        daemonRuntime.cancel()
      },
      gracefulShutdown: { await observationTermination.terminate() },
      complete: {
        events.record(FileManager.default.fileExists(atPath: path) ? "socket remained" : "socket removed")
      }
    )

    await observationCancelled.wait()
    #expect(events.values == ["runtime cancelled"])
    #expect(FileManager.default.fileExists(atPath: path))
    await observationCleanup.release()
    await terminationFinished.wait()

    #expect(events.values == ["runtime cancelled", "socket removed"])
    #expect(daemonRuntime.isCancelled)
    #expect(await blockedDaemon.isSuspended)
    await blockedDaemon.release()
    await daemonRuntime.value
  }

  /// The returned signal is sent when every termination the coordinator
  /// admitted has run to its end. Only the coordinator's actions own the
  /// lifetime, so a second admission holds it too and cannot record late.
  private func receiveTerminationTwice(
    cancelRuntime: @escaping DaemonTerminationCoordinator.RuntimeCancellation,
    gracefulShutdown: @escaping DaemonTerminationCoordinator.GracefulShutdown,
    complete: @escaping DaemonTerminationCoordinator.CompletionAction
  ) -> DaemonTestSignal {
    let finished = DaemonTestSignal()
    let lifetime = TerminationLifetime(ended: finished)
    let coordinator = DaemonTerminationCoordinator(
      cancelRuntime: cancelRuntime,
      gracefulShutdown: gracefulShutdown,
      complete: { withExtendedLifetime(lifetime) { complete() } }
    )
    coordinator.receiveTermination()
    coordinator.receiveTermination()
    return finished
  }
}

private final class TerminationLifetime: Sendable {
  private let ended: DaemonTestSignal

  init(ended: DaemonTestSignal) { self.ended = ended }

  deinit { ended.send() }
}

/// A one-shot signal for a single waiter. Cancelling the waiter, as the time
/// limit does, also ends the wait, so a missing signal fails instead of hanging.
struct DaemonTestSignal: Sendable {
  private let stream: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation

  init() { (stream, continuation) = AsyncStream<Void>.makeStream() }

  func send() { continuation.finish() }

  func wait() async {
    for await _ in stream {}
  }

  func received() async -> Bool {
    await wait()
    return !Task.isCancelled
  }
}

private final class TerminationEventLog: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String] = []

  var values: [String] {
    lock.lock(); defer { lock.unlock() }
    return storage
  }

  func record(_ value: String) {
    lock.lock(); defer { lock.unlock() }
    storage.append(value)
  }
}

private actor DaemonRuntimeBlocker {
  private var entered = false
  private var released = false
  private var blockers: [CheckedContinuation<Void, Never>] = []
  private var entryWaiters: [CheckedContinuation<Void, Never>] = []

  var isSuspended: Bool { !blockers.isEmpty }

  func wait() async {
    let waiters = entryWaiters
    entryWaiters.removeAll()
    entered = true
    for waiter in waiters { waiter.resume() }
    guard !released else { return }
    await withCheckedContinuation { blockers.append($0) }
  }

  func waitUntilEntered() async {
    guard !entered else { return }
    await withCheckedContinuation { entryWaiters.append($0) }
  }

  func release() {
    released = true
    let blockers = blockers
    self.blockers.removeAll()
    for blocker in blockers { blocker.resume() }
  }
}
