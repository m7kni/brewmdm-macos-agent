import Foundation
import Testing

import BrewMDMReportingTransport

@testable import BrewMDMDaemon
@testable import BrewMDMDaemonExecutable

@Suite("Daemon termination coordinator")
struct DaemonTerminationCoordinatorTests {
  @Test("shutdown completes after socket cleanup while a cancelled daemon runtime stays suspended")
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
    let socket = try BrewCommandObservationSocket(path: path)
    defer { socket.close() }
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { socket.makeReceiver() },
      recorder: BrewCommandTelemetryRecorder.userOrigin(
        directory: URL(fileURLWithPath: NSTemporaryDirectory())
      ),
      status: .available,
      report: { _ in nil },
      sleep: { _ in try await Task.sleep(for: .milliseconds(2)) }
    )
    await observationTermination.start { await runtime.run() }
    let daemonRuntime = Task { await blockedDaemon.wait() }
    await blockedDaemon.waitUntilEntered()
    #expect(FileManager.default.fileExists(atPath: path))
    let coordinator = DaemonTerminationCoordinator(
      cancelRuntime: {
        events.record("runtime cancelled")
        daemonRuntime.cancel()
      },
      gracefulShutdown: { await observationTermination.terminate() },
      complete: {
        events.record(FileManager.default.fileExists(atPath: path) ? "socket remained" : "socket removed")
      }
    )

    coordinator.receiveTermination()
    coordinator.receiveTermination()

    for _ in 0..<1_000 where !events.didComplete {
      await Task.yield()
    }

    #expect(events.values == ["runtime cancelled", "socket removed"])
    #expect(daemonRuntime.isCancelled)
    await blockedDaemon.release()
    await daemonRuntime.value
  }
}

private final class TerminationEventLog: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String] = []

  var values: [String] {
    lock.lock(); defer { lock.unlock() }
    return storage
  }

  var didComplete: Bool {
    lock.lock(); defer { lock.unlock() }
    return storage.last == "socket removed" || storage.last == "socket remained"
  }

  func record(_ value: String) {
    lock.lock(); defer { lock.unlock() }
    storage.append(value)
  }
}

private actor DaemonRuntimeBlocker {
  private var entered = false
  private var released = false
  private var blocker: CheckedContinuation<Void, Never>?
  private var entryWaiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    let waiters = entryWaiters
    entryWaiters.removeAll()
    entered = true
    for waiter in waiters { waiter.resume() }
    guard !released else { return }
    await withCheckedContinuation { blocker = $0 }
  }

  func waitUntilEntered() async {
    guard !entered else { return }
    await withCheckedContinuation { entryWaiters.append($0) }
  }

  func release() {
    released = true
    blocker?.resume()
    blocker = nil
  }
}
