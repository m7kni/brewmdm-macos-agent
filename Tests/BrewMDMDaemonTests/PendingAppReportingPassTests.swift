import BrewMDMInventoryCollector
import BrewMDMMacOSProcess
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

struct PendingAppReportingPassTests {
  @Test("the daemon's pending-app observer samples the process table once a pass")
  func daemonObserverSamplesOncePerPass() {
    let runner = CountingProcessRunner()
    let observer = DarwinUpgradeSafetyBlockingProcessDetector.pendingAppObserver(processRunner: runner)
    let pass = observer.observationPass()
    for name in ["first", "second", "third"] {
      _ = pass.observeRunningState(bundleIdentifier: "example.invalid.\(name)", sampledAt: 1_797_140_120)
    }
    #expect(runner.runs == 1)
    _ = observer.observationPass().observeRunningState(
      bundleIdentifier: "example.invalid.first", sampledAt: 1_797_140_240)
    #expect(runner.runs == 2)
  }

  // Prints the cost of one pass on the real host, without and with shared reads.
  // It asserts no duration: a hosted runner's timing is not stable.
  @Test("one pass over twenty absent apps on this host is timed both ways")
  func timesOnePass() {
    let observer = DarwinUpgradeSafetyBlockingProcessDetector.pendingAppObserver()
    let identifiers = (0 ..< 20).map { "example.invalid.absent-\($0)" }
    let observe = { (source: any PendingAppRunningStateObserving) in
      for identifier in identifiers {
        _ = source.observeRunningState(bundleIdentifier: identifier, sampledAt: 1_797_140_120)
      }
    }
    let clock = ContinuousClock()
    let perScope = clock.measure { observe(observer) }
    let shared = clock.measure { observe(observer.observationPass()) }
    print("pending-app pass of 20 scopes: per-scope reads \(perScope), shared reads \(shared)")
  }
}

private final class CountingProcessRunner: AppObservationProcessRunning {
  private let count = Mutex(0)

  var runs: Int { count.withLock { $0 } }

  func executablePath(forPID _: Int32) -> String? { nil }

  func run(
    executablePath _: String, arguments _: [String], maximumBytes _: Int, timeout _: TimeInterval
  ) -> AppObservationProcessResult? {
    count.withLock { $0 += 1 }
    return AppObservationProcessResult(exitStatus: 0, stdout: Data("/sbin/launchd".utf8))
  }
}
