import BrewMDMInventoryCollector
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMApp

@Suite("BrewMDM first-run explanation")
struct BrewMDMFirstRunTests {
  @Test("launch policy is app-local, versioned, and persists after first presentation")
  func persistsLaunchPolicy() {
    let suiteName = "BrewMDMFirstRunTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let first = BrewMDMFirstRunLaunchPolicy(defaults: defaults)
    #expect(first.shouldPresent)

    first.markShown()

    let later = BrewMDMFirstRunLaunchPolicy(defaults: defaults)
    #expect(!later.shouldPresent)
  }

  @Test("the explanatory steps do not skip when the daemon status changes")
  @MainActor
  func keepsStaticStepsStatic() throws {
    let flow = BrewMDMFirstRunFlow()
    let awaiting = try awaitingStatus()

    flow.observe(status: awaiting)
    #expect(flow.step == .whatItIs)
    flow.continueFromExplanation()
    flow.observe(status: .enrolled)
    #expect(flow.step == .whatItWillNotDo)
    flow.continueFromExplanation()
    flow.observe(status: .failedClosed)
    #expect(flow.step == .notifications)
  }

  @Test("Back and Continue document the explanatory path")
  @MainActor
  func navigatesExplanatorySteps() {
    let flow = BrewMDMFirstRunFlow()

    flow.continueFromExplanation()
    #expect(flow.step == .whatItWillNotDo)
    flow.back()
    #expect(flow.step == .whatItIs)
    flow.continueFromExplanation()
    flow.continueFromExplanation()
    #expect(flow.step == .notifications)
    flow.back()
    #expect(flow.step == .whatItWillNotDo)
  }

  @Test("Not now enters the live step without preparing notifications")
  @MainActor
  func skipsNotificationPreparation() async throws {
    let flow = BrewMDMFirstRunFlow(step: .notifications)
    let recorder = PreparationRecorder()

    flow.notNow(status: try awaitingStatus())

    #expect(flow.step == .live)
    #expect(await recorder.count == 0)
  }

  @Test("Allow notifications prepares once before entering the live step")
  @MainActor
  func preparesNotificationsOnce() async throws {
    let flow = BrewMDMFirstRunFlow(step: .notifications)
    let recorder = PreparationRecorder()

    let status = try awaitingStatus()
    await flow.allowNotifications(currentStatus: { status }) {
      await recorder.prepare()
    }

    #expect(await recorder.count == 1)
    #expect(flow.step == .live)
  }

  @Test("approval during notification preparation advances to the enrolled step")
  @MainActor
  func observesApprovalDuringNotificationPreparation() async throws {
    let flow = BrewMDMFirstRunFlow(step: .notifications)
    var status = try awaitingStatus()
    flow.observe(status: status)

    await flow.allowNotifications(currentStatus: { status }) {
      status = .enrolled
    }

    #expect(flow.step == .enrolled(newlyApproved: true))
  }

  @Test("the live step presents the supplied approval locator and a timeless rotation notice")
  @MainActor
  func presentsAwaitingApproval() throws {
    let presentation = try locator()
    let flow = BrewMDMFirstRunFlow(step: .live)

    flow.observe(status: .awaitingApproval(presentation))

    #expect(flow.step == .live)
    #expect(BrewMDMFirstRunCopy.rotation ==
      "A new code is issued when this one expires. Anything you shared before then stops working.")
    #expect(BrewMDMEnrollmentAccessibility.countdown(expiresAt: 100, now: Date(timeIntervalSince1970: 99)) == "0m 1s")
    #expect(BrewMDMEnrollmentAccessibility.spelledOut("K7Q-4M2-XZ9") ==
      "K, 7, Q, dash, 4, M, 2, dash, X, Z, 9")
  }

  @Test("an observed approval uses the newly approved handoff")
  @MainActor
  func usesNewlyApprovedHandoff() throws {
    let flow = BrewMDMFirstRunFlow(step: .live)

    flow.observe(status: try awaitingStatus())
    flow.observe(status: .enrolled)

    #expect(flow.step == .enrolled(newlyApproved: true))
  }

  @Test("an already enrolled Mac uses the conservative handoff")
  @MainActor
  func usesConservativeEnrolledHandoff() {
    let flow = BrewMDMFirstRunFlow(step: .notifications)

    flow.notNow(status: .enrolled)

    #expect(flow.step == .enrolled(newlyApproved: false))
    #expect(BrewMDMFirstRunCopy.alreadyEnrolledTitle == "This Mac is already enrolled")
    #expect(BrewMDMFirstRunCopy.menuBarHandoff ==
      "BrewMDM lives in the menu bar from now on. Open it any time to see what is installed or ask for something new.")
  }

  @Test("blocked live states remain on the live step and use the existing status hero")
  @MainActor
  func keepsBlockedStatesLive() throws {
    let flow = BrewMDMFirstRunFlow(step: .live)

    flow.observe(status: .starting)
    #expect(flow.step == .live)
    flow.observe(status: .notConverging(.policyTrustUnavailable))
    #expect(flow.step == .live)
    flow.observe(status: .failedClosed)
    #expect(flow.step == .live)
    flow.observe(status: .unavailable)
    #expect(flow.step == .live)
    #expect(BrewMDMNativePresentation.hero(
      status: .failedClosed,
      snapshot: nil,
      surface: .window
    ).title == "Enrollment is blocked")
  }

  @Test("the countdown clamps at zero and does not imply progress")
  func clampsCountdown() {
    #expect(BrewMDMEnrollmentAccessibility.countdown(expiresAt: 100, now: Date(timeIntervalSince1970: 101)) == "0m 0s")
  }

  /// The "four fixed read-only commands" sentence in `Sources/BrewMDMApp/BrewMDMFirstRun.swift`
  /// is a promise to users about what BrewMDM may read, so it is under an accuracy constraint
  /// rather than a design one. It names the ceiling — `.formulaMetadata` runs only when the
  /// policy lists catalogue formulae — so the bound is the case count of `HomebrewCommand`, not
  /// the number of commands any single collection issues.
  ///
  /// The switch below is deliberately exhaustive with **no `default:` arm**. Adding a case to
  /// `HomebrewCommand` breaks this test's compilation, which is the point: whoever adds a
  /// command has to come here, and then update the first-run copy in the same commit.
  @Test("the first-run promise names every command the inventory collector may run")
  func namesEveryHomebrewCommand() {
    func phrase(naming command: HomebrewCommand) -> String {
      switch command {
      case .inventory: "what is installed"
      case .formulaMetadata: "details of the formulae your policy lists"
      case .outdated: "what is outdated"
      case .version: "your Homebrew version"
      }
    }

    let everyCommand: [HomebrewCommand] = [
      .inventory, .formulaMetadata([]), .outdated, .version,
    ]
    let phrases = everyCommand.map(phrase(naming:))
    #expect(Set(phrases).count == everyCommand.count)
    #expect(everyCommand.count == BrewMDMFirstRunCopy.readOnlyCommandCount)
    for named in phrases {
      #expect(BrewMDMFirstRunCopy.readOnlyCommands.contains(named))
    }
    #expect(BrewMDMFirstRunCopy.readOnlyCommands.contains("four fixed read-only commands"))
    #expect(BrewMDMFirstRunCopy.readOnlyCommands ==
      "It reads your Homebrew inventory with four fixed read-only commands: what is installed, details of the formulae your policy lists, what is outdated, and your Homebrew version. It does not read your files, your browsing or your keystrokes.")
  }

  @Test("the first-run symbols remain native SF Symbols")
  func usesSpecifiedSymbols() {
    #expect(BrewMDMFirstRunCopy.whatItIsSymbol == "checkmark.shield")
    #expect(BrewMDMFirstRunCopy.whatItIsRowSymbols == [
      "arrow.down.circle", "trash", "list.bullet.clipboard",
    ])
    #expect(BrewMDMFirstRunCopy.whatItWillNotDoSymbol == "checkmark.circle.fill")
    #expect(BrewMDMFirstRunCopy.notificationsSymbol == "bell.badge")
    #expect(BrewMDMFirstRunCopy.enrolledSymbol == "checkmark.circle.fill")
  }

  private func awaitingStatus() throws -> BrewMDMAppStatus {
    .awaitingApproval(try locator())
  }

  private func locator() throws -> BrewMDMEnrollmentPresentation {
    let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
      verificationURI: "https://brewmdm.uk/activate-device?code=K7Q4M2XZ",
      locatorCode: "K7Q4M2XZ",
      expiresAt: 100,
      locatorRotated: true
    )
    guard case .awaitingApproval(let presentation) = BrewMDMAppStatus(snapshot: snapshot) else {
      Issue.record("expected awaiting approval presentation")
      throw CancellationError()
    }
    return presentation
  }
}

private actor PreparationRecorder {
  private(set) var count = 0

  func prepare() {
    count += 1
  }
}
