import Testing

@testable import BrewMDMApp

struct BrewMDMAppRelaunchPolicyTests {
  private static let runningVersion = "1.2.3-wave.9.abcdef0"
  private static let newerVersion = "1.2.3-wave.10.abcdef0"

  @Test("Only a strictly newer release can replace an idle companion", arguments: [
    "1.2.3-wave.10.abcdef0", "1.2.3", "1.2.3-wave.9.abcdef0", "1.2.3-wave.2.abcdef0", "incomplete",
  ])
  func checksVersion(_ installedVersion: String) {
    let policy = BrewMDMAppRelaunchPolicy(runningVersion: Self.runningVersion, expectedVersion: nil)
    let shouldRelaunch = policy.shouldRelaunch(installedVersion: installedVersion, isRunning: true, isIdle: true, isTrusted: true)
    #expect(shouldRelaunch == (installedVersion == Self.newerVersion || installedVersion == "1.2.3"))
  }

  @Test("Waits for active user work, then accepts the same trusted update")
  func waitsUntilIdle() {
    let policy = BrewMDMAppRelaunchPolicy(runningVersion: Self.runningVersion, expectedVersion: nil)
    #expect(!policy.shouldRelaunch(installedVersion: Self.newerVersion, isRunning: true, isIdle: false, isTrusted: true))
    #expect(policy.shouldRelaunch(installedVersion: Self.newerVersion, isRunning: true, isIdle: true, isTrusted: true))
  }

  @Test("A companion that has quit cannot start a replacement and an untrusted update cannot open")
  func refusesQuitOrUntrusted() {
    let policy = BrewMDMAppRelaunchPolicy(runningVersion: Self.runningVersion, expectedVersion: nil)
    #expect(!policy.shouldRelaunch(installedVersion: Self.newerVersion, isRunning: false, isIdle: true, isTrusted: true))
    #expect(!policy.shouldRelaunch(installedVersion: Self.newerVersion, isRunning: true, isIdle: true, isTrusted: false))
  }

  @Test("Stops a mismatched handoff from repeating and allows later updates after a correct handoff")
  func guardsAgainstLoops() {
    let wrongCopy = BrewMDMAppRelaunchPolicy(runningVersion: Self.runningVersion, expectedVersion: Self.newerVersion)
    let rightCopy = BrewMDMAppRelaunchPolicy(runningVersion: Self.newerVersion, expectedVersion: Self.newerVersion)
    #expect(!wrongCopy.shouldRelaunch(installedVersion: Self.newerVersion, isRunning: true, isIdle: true, isTrusted: true))
    #expect(!rightCopy.shouldRelaunch(installedVersion: Self.newerVersion, isRunning: true, isIdle: true, isTrusted: true))
    #expect(rightCopy.shouldRelaunch(installedVersion: "1.2.3-wave.11.abcdef0", isRunning: true, isIdle: true, isTrusted: true))
  }
}
