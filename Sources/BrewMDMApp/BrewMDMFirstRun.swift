import AppKit
import BrewMDMBuild
import Foundation
import SwiftUI

struct BrewMDMFirstRunLaunchPolicy {
  static let shownKey =
    "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).app.first-run.v1.shown"

  private let defaults: UserDefaults
  let shouldPresent: Bool
  let expectedRelaunchVersion: String?

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    expectedRelaunchVersion = defaults.volatileDomain(forName: UserDefaults.argumentDomain)[
      BrewMDMAppRelaunchPolicy.expectedVersionKey
    ] as? String
    shouldPresent = expectedRelaunchVersion == nil && !defaults.bool(forKey: Self.shownKey)
  }

  func markShown() {
    defaults.set(true, forKey: Self.shownKey)
  }
}

enum BrewMDMFirstRunStep: Equatable {
  case whatItIs
  case whatItWillNotDo
  case notifications
  case live
  case enrolled(newlyApproved: Bool)
}

@MainActor
final class BrewMDMFirstRunFlow: ObservableObject {
  @Published private(set) var step: BrewMDMFirstRunStep
  @Published private(set) var isPreparingNotifications = false

  private var observedAwaitingApproval = false

  init(step: BrewMDMFirstRunStep = .whatItIs) {
    self.step = step
  }

  func continueFromExplanation() {
    switch step {
    case .whatItIs:
      step = .whatItWillNotDo
    case .whatItWillNotDo:
      step = .notifications
    case .notifications, .live, .enrolled:
      return
    }
  }

  func back() {
    switch step {
    case .whatItWillNotDo:
      step = .whatItIs
    case .notifications:
      step = .whatItWillNotDo
    case .whatItIs, .live, .enrolled:
      return
    }
  }

  func notNow(status: BrewMDMAppStatus) {
    guard step == .notifications else { return }
    enterLive(status: status)
  }

  func allowNotifications(
    currentStatus: @escaping @MainActor () -> BrewMDMAppStatus,
    prepare: @escaping @MainActor () async -> Void
  ) async {
    guard step == .notifications, !isPreparingNotifications else { return }
    isPreparingNotifications = true
    await prepare()
    isPreparingNotifications = false
    enterLive(status: currentStatus())
  }

  func observe(status: BrewMDMAppStatus) {
    if case .awaitingApproval = status {
      observedAwaitingApproval = true
    }
    guard step == .live else { return }
    if status.isEnrolled {
      step = .enrolled(newlyApproved: observedAwaitingApproval)
    }
  }

  private func enterLive(status: BrewMDMAppStatus) {
    if case .awaitingApproval = status {
      observedAwaitingApproval = true
    }
    if status.isEnrolled {
      step = .enrolled(newlyApproved: observedAwaitingApproval)
    } else {
      step = .live
    }
  }
}

enum BrewMDMFirstRunCopy {
  static let whatItIsSymbol = "checkmark.shield"
  static let whatItIsRowSymbols = [
    "arrow.down.circle", "trash", "list.bullet.clipboard",
  ]
  static let whatItWillNotDoSymbol = "checkmark.circle.fill"
  static let notificationsSymbol = "bell.badge"
  static let enrolledSymbol = "checkmark.circle.fill"

  /// The number of read-only Homebrew commands named in ``readOnlyCommands``.
  ///
  /// This is the **ceiling**, not a per-pass count: the formula-metadata command runs only when
  /// the policy lists catalogue formulae. The sentence is a bound on what the app may do, so do
  /// not soften it to "up to four" or recount it against a single collection.
  ///
  /// This is an accuracy constraint, not a design one — it is a promise to users. If
  /// `HomebrewInventoryCollector.collect` gains or loses a command, this count and the copy
  /// below change in the **same commit**. `BrewMDMFirstRunTests.namesEveryHomebrewCommand`
  /// switches exhaustively over `HomebrewCommand` so a new case fails to compile there first,
  /// and asserts this count against a `CaseIterable` mirror so it cannot be left stale.
  static let readOnlyCommandCount = 4
  static let readOnlyCommands =
    "It reads your Homebrew inventory with four fixed read-only commands: what is installed, details of the formulae your policy lists, what is outdated, and your Homebrew version. It does not read your files, your browsing or your keystrokes."

  static let notificationExplanation =
    "BrewMDM can notify you about enrollment, compliance, software requests, software changes and agent updates. "
    + "You may also see upgrade reminders and administrator messages."

  static let rotation =
    "A new code is issued when this one expires. Anything you shared before then stops working."
  static let menuBarHandoff =
    "BrewMDM lives in the menu bar from now on. Open it any time to see what is installed or ask for something new."
  static let alreadyEnrolledTitle = "This Mac is already enrolled"
}

struct BrewMDMFirstRunView: View {
  @ObservedObject var status: BrewMDMStatusViewModel
  let launchPolicy: BrewMDMFirstRunLaunchPolicy
  @StateObject private var flow = BrewMDMFirstRunFlow()
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      // The footer carries Back/Continue, so it stays outside the scroll view and is always
      // reachable. `.basedOnSize` means this is inert at sizes where the step already fits —
      // it only engages when the window is small or Dynamic Type is large, and then the step
      // scrolls instead of clipping the footer off the bottom.
      ScrollView {
        content
          .frame(maxWidth: .infinity, alignment: .topLeading)
      }
      .scrollBounceBehavior(.basedOnSize)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      footer
    }
    .padding(28)
    .onAppear {
      launchPolicy.markShown()
      flow.observe(status: status.status)
    }
    .onChange(of: status.status) { _, nextStatus in
      flow.observe(status: nextStatus)
    }
  }

  @ViewBuilder
  private var content: some View {
    switch flow.step {
    case .whatItIs:
      whatItIs
    case .whatItWillNotDo:
      whatItWillNotDo
    case .notifications:
      notifications
    case .live:
      liveStatus
    case .enrolled(let newlyApproved):
      enrolled(newlyApproved: newlyApproved)
    }
  }

  private var whatItIs: some View {
    VStack(alignment: .leading, spacing: 16) {
      Image(systemName: BrewMDMFirstRunCopy.whatItIsSymbol)
        .font(.largeTitle)
        .foregroundStyle(BrewMDMNativeColors.accent)
        .accessibilityHidden(true)
      Text("BrewMDM manages Homebrew on this Mac")
        .font(.title2.weight(.semibold))
      Text(
        "Your organisation decides which command-line software is required, permitted and prohibited. BrewMDM keeps this Mac in line with that, and gives you a catalogue you can install from without raising a ticket."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      VStack(alignment: .leading, spacing: 10) {
        firstRunRow(
          "Installs the packages your policy requires",
          symbol: BrewMDMFirstRunCopy.whatItIsRowSymbols[0]
        )
        firstRunRow(
          "Removes the ones it prohibits",
          symbol: BrewMDMFirstRunCopy.whatItIsRowSymbols[1]
        )
        firstRunRow(
          "Reports what is installed, so your administrator can see it",
          symbol: BrewMDMFirstRunCopy.whatItIsRowSymbols[2]
        )
      }
    }
  }

  // The read-only-commands reassurance names all four commands, so it wraps to an extra line and
  // this is the tallest of the five steps. The copy is fixed (see `BrewMDMFirstRunCopy`), so the
  // extra line is absorbed in this step's own spacing rather than by shortening the sentence:
  // 12 instead of the 16 the other steps use, and 8 instead of 10 between the reassurances.
  // The `content` ScrollView in `body` is the backstop for the sizes this cannot cover.
  private var whatItWillNotDo: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("What it will not do")
        .font(.title2.weight(.semibold))
      Text("Worth reading once, so you know what is running on your Mac.")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      GroupBox {
        VStack(alignment: .leading, spacing: 8) {
          reassurance(
            "Nothing is installed or removed unless the server authorises that exact package first."
          )
          reassurance(BrewMDMFirstRunCopy.readOnlyCommands)
          reassurance(
            "Your organisation can send managed scripts. You can check Activity while a script runs."
          )
          reassurance("Software you installed yourself that policy permits is left alone.")
        }
      }
    }
  }

  private var notifications: some View {
    VStack(alignment: .leading, spacing: 16) {
      Image(systemName: BrewMDMFirstRunCopy.notificationsSymbol)
        .font(.largeTitle)
        .foregroundStyle(BrewMDMNativeColors.accent)
        .accessibilityHidden(true)
      Text("Let BrewMDM tell you when something changes")
        .font(.title2.weight(.semibold))
      Text(BrewMDMFirstRunCopy.notificationExplanation)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      GroupBox {
        Text(
          "You can still open BrewMDM to check status and read messages. Change notifications in System Settings."
        )
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  @ViewBuilder
  private var liveStatus: some View {
    switch status.status {
    case .awaitingApproval(let presentation):
      awaitingApproval(presentation)
    case .enrolled, .notConverging(.reportDeliveryWaiting):
      enrolled(newlyApproved: false)
    case .starting, .notConfigured, .notConverging, .failedClosed, .unavailable:
      BrewMDMStatusHero(
        presentation: BrewMDMNativePresentation.hero(
          status: status.status,
          snapshot: status.snapshot,
          surface: .window
        )
      )
    }
  }

  private func awaitingApproval(_ presentation: BrewMDMEnrollmentPresentation) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      BrewMDMApprovalTimeline(presentation: presentation, model: status) { code, now in
        VStack(alignment: .leading, spacing: 16) {
          Text("Send this code to your administrator")
            .font(.title2.weight(.semibold))
          Text(
            "They approve this Mac in the BrewMDM console. It cannot be approved here, and nothing happens until they do."
          )
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          let countdown = BrewMDMEnrollmentAccessibility.countdown(
            expiresAt: presentation.expiresAt, now: now)
          GroupBox {
            VStack(spacing: 12) {
              VStack(spacing: 12) {
                Text(code)
                  .font(.title.monospaced().weight(.semibold))
                  .textSelection(.enabled)
                LabeledContent("Expires in", value: countdown)
                  .accessibilityIdentifier("brewmdm-enrollment-expiry")
                  .accessibilityRespondsToUserInteraction(false)
              }
              .accessibilityElement(children: .ignore)
              .accessibilityLabel(
                BrewMDMEnrollmentAccessibility.label(
                  code: code,
                  expiresAt: presentation.expiresAt,
                  now: now
                )
              )
              .accessibilityIdentifier("brewmdm-enrollment-code")
              Button("Copy code") {
                if let current = presentation.currentCode(at: .now) { copy(current) }
              }
                .buttonStyle(.borderedProminent)
                .tint(BrewMDMNativeColors.prominentButtonFill)
            }
            .frame(maxWidth: .infinity)
          }
          GroupBox {
            Text(BrewMDMFirstRunCopy.rotation)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      Text("You can close this. The menu bar keeps waiting.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func enrolled(newlyApproved: Bool) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      Image(systemName: BrewMDMFirstRunCopy.enrolledSymbol)
        .font(.largeTitle)
        .foregroundStyle(BrewMDMNativeColors.accent)
        .accessibilityHidden(true)
      Text(newlyApproved ? "This Mac is enrolled" : BrewMDMFirstRunCopy.alreadyEnrolledTitle)
        .font(.title2.weight(.semibold))
      if newlyApproved {
        Text(
          "Policy is being applied now. Required packages install in the background, and you will see them in Activity."
        )
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      GroupBox {
        Text(BrewMDMFirstRunCopy.menuBarHandoff)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  @ViewBuilder
  private var footer: some View {
    HStack {
      Text("Step \(stepNumber) of 5")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
      switch flow.step {
      case .whatItIs:
        Button("Continue") { flow.continueFromExplanation() }
          .buttonStyle(.borderedProminent)
          .tint(BrewMDMNativeColors.prominentButtonFill)
      case .whatItWillNotDo:
        Button("Back") { flow.back() }
          .buttonStyle(.bordered)
        Button("Continue") { flow.continueFromExplanation() }
          .buttonStyle(.borderedProminent)
          .tint(BrewMDMNativeColors.prominentButtonFill)
      case .notifications:
        Button("Not now") { flow.notNow(status: status.status) }
          .buttonStyle(.bordered)
        Button("Allow notifications") {
          Task {
            await flow.allowNotifications(currentStatus: { status.status }) {
              await status.prepareNotifications()
            }
          }
        }
        .buttonStyle(.borderedProminent)
        .tint(BrewMDMNativeColors.prominentButtonFill)
        .disabled(flow.isPreparingNotifications)
      case .live:
        EmptyView()
      case .enrolled:
        Button("Done") { dismiss() }
          .buttonStyle(.borderedProminent)
          .tint(BrewMDMNativeColors.prominentButtonFill)
      }
    }
  }

  private var stepNumber: Int {
    switch flow.step {
    case .whatItIs: 1
    case .whatItWillNotDo: 2
    case .notifications: 3
    case .live: 4
    case .enrolled: 5
    }
  }

  private func firstRunRow(_ title: String, symbol: String) -> some View {
    Label(title, systemImage: symbol)
      .foregroundStyle(.primary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func reassurance(_ title: String) -> some View {
    Label(title, systemImage: BrewMDMFirstRunCopy.whatItWillNotDoSymbol)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func copy(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
  }
}
