import BrewMDMReleaseVersion
import Foundation

struct BrewMDMAppRelaunchPolicy {
  static let expectedVersionKey = "BrewMDMExpectedRelaunchVersion"
  static let bundleVersionKey = "CFBundleShortVersionString"

  let runningVersion: String
  let expectedVersion: String?

  // A launch that came back as the wrong version must not start another handoff.
  var canMonitor: Bool { expectedVersion == nil || expectedVersion == runningVersion }

  func shouldRelaunch(
    installedVersion: String, isRunning: Bool, isIdle: Bool, isTrusted: @autoclosure () -> Bool
  ) -> Bool {
    isRunning && isIdle && canMonitor
      && BrewMDMReleaseVersionOrdering.compare(installedVersion, runningVersion) == .orderedDescending
      && isTrusted()
  }
}
