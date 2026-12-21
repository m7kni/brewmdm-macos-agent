import Foundation
import Testing

struct PendingAppReportingDetectorTests {
  @Test("daemon pending-app reporting uses the upgrade-safety detector")
  func daemonSelectsUpgradeSafetyDetector() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(
      contentsOf: root.appendingPathComponent("Sources/BrewMDMDaemon/main.swift"),
      encoding: .utf8)
    #expect(
      source.contains("pendingAppObserver: DarwinUpgradeSafetyBlockingProcessDetector."),
      "Pending-app reporting must reuse DarwinUpgradeSafetyBlockingProcessDetector")
  }
}
