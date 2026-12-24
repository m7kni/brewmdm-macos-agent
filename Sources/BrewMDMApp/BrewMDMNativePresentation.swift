import BrewMDMProtocol
import BrewMDMXPC
import Foundation

enum BrewMDMStatusTone: Equatable, Sendable {
  case accent
  case success
  case warning
  case ember
  case neutral
}

enum BrewMDMStatusSurface: Sendable {
  case popover
  case window
}

struct BrewMDMStatusHeroPresentation: Equatable, Sendable {
  let symbol: String
  let title: String
  let detail: String
  let tone: BrewMDMStatusTone
}

struct BrewMDMMenuBarPresentation: Equatable, Sendable {
  let symbol: String
  let word: String?
}

struct BrewMDMOperationStatePresentation: Equatable, Sendable {
  let title: String
  let detail: String?
  let symbol: String
  let tone: BrewMDMStatusTone
}

enum BrewMDMMainDestination: String, CaseIterable, Identifiable, Sendable {
  case overview
  case software
  case activity
  case enrollment
  case diagnostics
  case settings

  var id: Self { self }

  var title: String {
    switch self {
    case .overview: "Overview"
    case .software: "Software"
    case .activity: "Activity"
    case .enrollment: "Enrollment"
    case .diagnostics: "Diagnostics"
    case .settings: "Settings"
    }
  }

  var symbol: String {
    switch self {
    case .overview: "checkmark.shield"
    case .software: "shippingbox"
    case .activity: "waveform.path.ecg"
    case .enrollment: "person.badge.key"
    case .diagnostics: "stethoscope"
    case .settings: "gearshape"
    }
  }

  func isEnabled(
    status: BrewMDMAppStatus,
    connection: BrewMDMDaemonConnectionPresentation
  ) -> Bool {
    if connection == .disconnected {
      return self == .overview || self == .diagnostics || self == .settings
    }

    switch status {
    case .enrolled, .notConverging(.reportDeliveryWaiting):
      return true
    case .notConverging:
      return self != .software
    case .starting, .notConfigured, .awaitingApproval, .failedClosed:
      return self != .software && self != .activity
    case .unavailable:
      return self == .overview || self == .diagnostics || self == .settings
    }
  }
}

enum BrewMDMNativePresentation {
  static let enrollmentApprovalSteps = [
    "Send the code to whoever administers your Macs.",
    "They approve this Mac in the BrewMDM console. It cannot be approved here.",
    "You get a notification, and the menu-bar icon stops asking for approval.",
  ]

  static let enrollmentCloseableGuidance =
    "You can close this window. BrewMDM keeps waiting in the menu bar."

  static func menuBar(
    status: BrewMDMAppStatus,
    snapshot: BrewMDMDaemonStatusSnapshot?,
    connection: BrewMDMDaemonConnectionPresentation
  ) -> BrewMDMMenuBarPresentation {
    // Operations and deadlines still matter while a report waits.
    let shown: BrewMDMAppStatus = status.isEnrolled ? .enrolled : status
    if connection == .connected,
      case .enrolled = shown,
      let operation = snapshot?.activeOperation,
      operation.state == .running
    {
      return BrewMDMMenuBarPresentation(
        symbol: "arrow.down.circle",
        word: operationWord(operation.operation)
      )
    }

    switch shown {
    case .enrolled
    where snapshot?.upgradeDeferrals.contains(where: {
      $0.state == .deadlineForced || $0.state == .deadlineBlockedDetectionUnavailable
    }) == true:
      return BrewMDMMenuBarPresentation(
        symbol: "clock.badge.exclamationmark",
        word: nil
      )
    case .enrolled where snapshot?.compliance == .nonCompliant:
      return BrewMDMMenuBarPresentation(
        symbol: "checkmark.shield.trianglebadge.exclamationmark",
        word: nil
      )
    case .enrolled
    where snapshot?.upgradeDeferrals.contains(where: \.state.isActionable) == true:
      return BrewMDMMenuBarPresentation(
        symbol: "clock.arrow.circlepath",
        word: nil
      )
    case .enrolled:
      return BrewMDMMenuBarPresentation(symbol: "checkmark.shield", word: nil)
    case .notConverging:
      return BrewMDMMenuBarPresentation(
        symbol: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
        word: nil
      )
    case .awaitingApproval:
      return BrewMDMMenuBarPresentation(
        symbol: "person.badge.clock",
        word: "Approve"
      )
    case .starting where snapshot?.enrollmentApprovalSource == .organisationalAuthorisation:
      return BrewMDMMenuBarPresentation(
        symbol: "building.2.crop.circle",
        word: "Enrolling"
      )
    case .starting, .notConfigured:
      return BrewMDMMenuBarPresentation(symbol: "hourglass", word: nil)
    case .failedClosed, .unavailable:
      return BrewMDMMenuBarPresentation(
        symbol: "exclamationmark.shield",
        word: nil
      )
    }
  }

  static func hero(
    status: BrewMDMAppStatus,
    snapshot: BrewMDMDaemonStatusSnapshot?,
    surface: BrewMDMStatusSurface
  ) -> BrewMDMStatusHeroPresentation {
    switch status {
    case .starting where snapshot?.enrollmentApprovalSource == .organisationalAuthorisation:
      return BrewMDMStatusHeroPresentation(
        symbol: "building.2.crop.circle",
        title: "Organisational enrollment",
        detail: "This Mac is enrolling under an organisational authorisation.",
        tone: .neutral
      )
    case .starting:
      return BrewMDMStatusHeroPresentation(
        symbol: "hourglass",
        title: "Starting up",
        detail: "",
        tone: .neutral
      )
    case .notConfigured:
      return BrewMDMStatusHeroPresentation(
        symbol: "hourglass",
        title: "Waiting for enrollment settings",
        detail: "Your organisation has not sent this Mac its enrollment settings yet. BrewMDM checks again every 30 seconds.",
        tone: .neutral
      )
    case .awaitingApproval:
      return BrewMDMStatusHeroPresentation(
        symbol: "person.badge.clock",
        title: surface == .popover
          ? "Waiting for approval"
          : "Waiting for an administrator to approve this Mac",
        detail: surface == .popover
          ? "Your administrator approves this Mac in the BrewMDM console. Send them a current code."
          : "Until then BrewMDM does nothing: no policy, no installs, no removals.",
        tone: .warning
      )
    case .enrolled where snapshot?.compliance == .nonCompliant:
      return BrewMDMStatusHeroPresentation(
        symbol: "checkmark.shield.trianglebadge.exclamationmark",
        title: "This Mac needs attention",
        detail: enrollmentProvenancePrefix(snapshot)
          + "It is enrolled, but it is not in line with policy.",
        tone: .warning
      )
    case .enrolled where snapshot?.compliance == .notEvaluated:
      return BrewMDMStatusHeroPresentation(
        symbol: "checkmark.shield",
        title: "This Mac is enrolled",
        detail: enrollmentProvenancePrefix(snapshot)
          + "Policy has not been evaluated on this Mac yet.",
        tone: .accent
      )
    case .enrolled:
      return BrewMDMStatusHeroPresentation(
        symbol: "checkmark.shield",
        title: "This Mac is enrolled",
        detail: enrollmentProvenancePrefix(snapshot)
          + "This Mac met policy at its last check.",
        tone: .accent
      )
    case .notConverging(let reason):
      return blockingHero(reason)
    case .failedClosed:
      return BrewMDMStatusHeroPresentation(
        symbol: "exclamationmark.shield",
        title: "Enrollment is blocked",
        detail: "Contact your administrator.",
        tone: .ember
      )
    case .unavailable:
      return BrewMDMStatusHeroPresentation(
        symbol: "exclamationmark.shield",
        title: "Status is unavailable",
        detail: "BrewMDM cannot reach the local service. Try again. If this continues, contact your administrator.",
        tone: .neutral
      )
    }
  }

  static func checkInText(_ timestamp: UInt64, timeZone: TimeZone = .autoupdatingCurrent) -> String {
    var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
    style.timeZone = timeZone
    return Date(timeIntervalSince1970: TimeInterval(timestamp)).formatted(style)
  }

  private static func enrollmentProvenancePrefix(
    _ snapshot: BrewMDMDaemonStatusSnapshot?
  ) -> String {
    snapshot?.enrollmentApprovalSource == .organisationalAuthorisation
      ? "Enrolled under an organisational authorisation. "
      : ""
  }

  static func sidebarStatus(
    status: BrewMDMAppStatus,
    snapshot: BrewMDMDaemonStatusSnapshot?,
    connection: BrewMDMDaemonConnectionPresentation
  ) -> (text: String, tone: BrewMDMStatusTone) {
    guard connection == .connected else { return ("Not connected", .neutral) }
    switch status {
    case .starting:
      return ("Starting", .neutral)
    case .notConfigured:
      return ("Not configured", .neutral)
    case .awaitingApproval:
      return ("Waiting for approval", .warning)
    case .enrolled where snapshot?.compliance == .nonCompliant:
      return ("Needs attention", .warning)
    case .enrolled where snapshot?.compliance == .notEvaluated:
      return ("Enrolled · not yet evaluated", .accent)
    case .enrolled:
      return ("Enrolled", .accent)
    case .notConverging(.reportDeliveryWaiting):
      return ("Enrolled · changes waiting", .warning)
    case .notConverging:
      return ("Needs attention", .warning)
    case .failedClosed:
      return ("Blocked", .ember)
    case .unavailable:
      return ("Not connected", .neutral)
    }
  }

  static func lastKnownState(_ snapshot: BrewMDMDaemonStatusSnapshot?) -> String? {
    guard let snapshot else { return nil }
    switch snapshot.state {
    case .starting:
      return "Starting"
    case .notConfigured:
      return "Not configured"
    case .awaitingApproval:
      return "Waiting for approval"
    case .enrolled where snapshot.compliance == .nonCompliant:
      return "Enrolled · needs attention"
    case .enrolled where snapshot.compliance == .notEvaluated:
      return "Enrolled · not yet evaluated"
    case .enrolled:
      return "Enrolled · compliant"
    case .enrolledNotConverging where snapshot.blockingReason == .reportDeliveryWaiting:
      return "Enrolled · changes waiting"
    case .enrolledNotConverging:
      return "Needs attention"
    case .failedClosed:
      return "Blocked"
    }
  }

  static func diagnosticsText(
    status: BrewMDMAppStatus,
    snapshot: BrewMDMDaemonStatusSnapshot?,
    connection: BrewMDMDaemonConnectionPresentation,
    isSnapshotStale: Bool
  ) -> String {
    let statusValue: String
    switch status {
    case .starting: statusValue = "starting"
    case .notConfigured: statusValue = "not-configured"
    case .awaitingApproval: statusValue = "awaiting-approval"
    case .enrolled: statusValue = "enrolled"
    case .notConverging: statusValue = "enrolled-not-converging"
    case .failedClosed: statusValue = "failed-closed"
    case .unavailable: statusValue = "unavailable"
    }
    let operation = snapshot?.activeOperation
    let recent = snapshot?.recentOperation
    return [
      "connection: \(connection == .connected ? "connected" : "disconnected")",
      "state: \(statusValue)",
      "snapshotStale: \(isSnapshotStale)",
      "appIdentity: \(BrewMDMExecutableContract.appBundleIdentifier)",
      "daemonIdentity: \(BrewMDMExecutableContract.daemonBundleIdentifier)",
      "refreshIntervalSeconds: \(CompanionAppRuntimeLimitsV1.statusRefreshIntervalSeconds)",
      "buildVariant: \(snapshot?.buildVariant.rawValue ?? "not-supplied")",
      "enrollmentApprovalSource: \(snapshot?.enrollmentApprovalSource?.rawValue ?? "not-supplied")",
      "packageIdentifier: \(snapshot?.buildVariant.installerPackageIdentifier ?? "not-supplied")",
      "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
      "homebrewPrefix: unavailable",
      "snapshotState: \(snapshot?.state.rawValue ?? "not-supplied")",
      "compliance: \(snapshot?.compliance.rawValue ?? "not-supplied")",
      "blockingReason: \(snapshot?.blockingReason?.rawValue ?? "not-supplied")",
      "lastCheckInAt: \(snapshot?.lastCheckInAt.map(String.init) ?? "not-supplied")",
      "activeOperation: \(operation.map(operationSummary) ?? "not-supplied")",
      "recentOperation: \(recent.map(operationSummary) ?? "not-supplied")",
    ].joined(separator: "\n")
  }

  private static func blockingHero(
    _ reason: BrewMDMDaemonBlockingReason
  ) -> BrewMDMStatusHeroPresentation {
    switch reason {
    case .policyTrustUnavailable:
      return BrewMDMStatusHeroPresentation(
        symbol: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
        title: "Policy trust is not converging",
        detail:
          "This Mac keeps the last policy it verified, and nothing is installed or removed while it stays this way.",
        tone: .warning
      )
    case .policyAuthorityChanged:
      return BrewMDMStatusHeroPresentation(
        symbol: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
        title: "This Mac is enrolled under a different authority",
        detail:
          "It keeps the last policy it verified and will not install or remove anything until it is re-enrolled. Software already on this Mac is untouched.",
        tone: .warning
      )
    case .inventoryPublicationUnavailable:
      return BrewMDMStatusHeroPresentation(
        symbol: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
        title: "Inventory publication is blocked",
        detail:
          "Policy still applies. Your administrator cannot see what is installed here until this clears.",
        tone: .warning
      )
    case .reportDeliveryWaiting:
      return BrewMDMStatusHeroPresentation(
        symbol: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
        title: "Software changes are waiting",
        detail:
          "Your organisation's server has not yet accepted this Mac's last change report. Changes resume when it does.",
        tone: .warning
      )
    }
  }

  static func operationState(
    _ state: BrewMDMDaemonOperationState
  ) -> BrewMDMOperationStatePresentation {
    switch state {
    case .offered:
      BrewMDMOperationStatePresentation(
        title: "Preparing",
        detail: nil,
        symbol: "clock",
        tone: .neutral
      )
    case .running:
      BrewMDMOperationStatePresentation(
        title: "Running",
        detail: nil,
        symbol: "arrow.down.circle",
        tone: .accent
      )
    case .succeeded:
      BrewMDMOperationStatePresentation(
        title: "Succeeded",
        detail: nil,
        symbol: "checkmark.circle",
        tone: .success
      )
    case .failed:
      BrewMDMOperationStatePresentation(
        title: "Failed",
        detail: nil,
        symbol: "xmark.circle",
        tone: .ember
      )
    case .cancelled:
      BrewMDMOperationStatePresentation(
        title: "Cancelled",
        detail: nil,
        symbol: "minus.circle",
        tone: .neutral
      )
    case .expired:
      BrewMDMOperationStatePresentation(
        title: "Expired",
        detail: "The authorisation expired before it ran.",
        symbol: "exclamationmark.triangle",
        tone: .warning
      )
    case .denied:
      BrewMDMOperationStatePresentation(
        title: "Denied by policy",
        detail: nil,
        symbol: "xmark.circle",
        tone: .ember
      )
    }
  }

  static func operationState(
    _ operation: BrewMDMDaemonOperationSummary
  ) -> BrewMDMOperationStatePresentation {
    let base = operationState(operation.state)
    let detail: String? = switch operation.state {
    case .denied:
      "\(operation.targetIdentity) was blocked by your organisation's policy. Ask your administrator if you need it."
    case .failed:
      "\(operation.targetIdentity) could not be changed safely under your organisation's policy."
    default:
      base.detail
    }
    return BrewMDMOperationStatePresentation(
      title: base.title,
      detail: detail,
      symbol: base.symbol,
      tone: base.tone
    )
  }

  static func operationTitle(_ operation: BrewMDMDaemonOperationSummary) -> String {
    switch operation.state {
    case .offered:
      operationState(.offered).title
    case .running:
      "\(runningOperationWord(operation.operation)) \(operation.targetIdentity)"
    case .succeeded, .failed, .cancelled, .expired, .denied:
      operationAction(operation.operation)
    }
  }

  private static func operationWord(_ operation: HomebrewPolicyOperationV1) -> String? {
    switch operation {
    case .install: "Installing"
    case .upgrade: nil
    case .uninstall: "Removing"
    case .tapAdd: "Adding tap"
    }
  }

  private static func runningOperationWord(_ operation: HomebrewPolicyOperationV1) -> String {
    switch operation {
    case .install: "Installing"
    case .upgrade: "Upgrading"
    case .uninstall: "Removing"
    case .tapAdd: "Adding tap"
    }
  }

  private static func operationAction(_ operation: HomebrewPolicyOperationV1) -> String {
    switch operation {
    case .install: "Install"
    case .upgrade: "Upgrade"
    case .uninstall: "Uninstall"
    case .tapAdd: "Add Tap"
    }
  }

  static func operationSummary(
    _ operation: BrewMDMDaemonOperationSummary
  ) -> String {
    let finishedAt = operation.finishedAt.map(String.init) ?? "not-supplied"
    return [
      operation.operation.rawValue,
      operation.targetKind.rawValue,
      operation.targetIdentity,
      operation.state.rawValue,
      "finishedAt=\(finishedAt)",
    ].joined(separator: " ")
  }
}
