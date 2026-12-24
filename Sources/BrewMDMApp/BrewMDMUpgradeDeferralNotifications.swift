import BrewMDMXPC
import Foundation

enum BrewMDMUpgradeDeferralEscalationLevel: Int, Comparable, CaseIterable, Sendable {
  case initial = 0
  case oneDay = 1
  case fourHours = 2
  case oneHour = 3
  case fifteenMinutes = 4
  case deadlineReached = 5
  case deadlineStarted = 6

  static func < (lhs: Self, rhs: Self) -> Bool {
    lhs.rawValue < rhs.rawValue
  }

  var urgency: BrewMDMNotificationUrgency {
    switch self {
    case .initial, .oneDay, .fourHours:
      .standard
    case .oneHour, .fifteenMinutes, .deadlineReached, .deadlineStarted:
      .timeSensitive
    }
  }
}

/// Tracks deadline escalation and notice periods independently so quiet-hours
/// notifications cannot suppress the notice when a grace period begins.
struct BrewMDMUpgradeDeferralNotificationTracker: Sendable {
  static let bannerPrefix = "upgrade-deferral."

  static func bannerID(_ deferral: BrewMDMDaemonUpgradeDeferralSummary) -> String {
    "\(bannerPrefix)\(deferral.presentationID.uuidString).\(deferral.state.rawValue)"
  }

  private static let oneDaySeconds: UInt64 = 24 * 60 * 60
  private static let fourHoursSeconds: UInt64 = 4 * 60 * 60
  private static let oneHourSeconds: UInt64 = 60 * 60
  private static let fifteenMinutesSeconds: UInt64 = 15 * 60

  private var highestNotifiedLevel: [UUID: BrewMDMUpgradeDeferralEscalationLevel] = [:]
  private var notifiedGraceEndsAt: [UUID: UInt64] = [:]

  mutating func notifications(
    for deferrals: [BrewMDMDaemonUpgradeDeferralSummary],
    now: Date
  ) -> [BrewMDMCompanionNotification] {
    let activeIDs = Set(deferrals.map(\.presentationID))
    highestNotifiedLevel = highestNotifiedLevel.filter { activeIDs.contains($0.key) }
    notifiedGraceEndsAt = notifiedGraceEndsAt.filter { activeIDs.contains($0.key) }

    let nowSeconds = UInt64(max(0, now.timeIntervalSince1970.rounded(.down)))
    var emitted: [BrewMDMCompanionNotification] = []
    for deferral in deferrals {
      let id = deferral.presentationID
      let level = Self.escalationLevel(for: deferral, nowSeconds: nowSeconds)
      let escalated = highestNotifiedLevel[id].map { level > $0 } ?? true
      if escalated {
        highestNotifiedLevel[id] = level
      }
      // The end timestamp is stable across repeated observations and replacement offers.
      if deferral.state == .notificationGrace,
        let graceEndsAt = deferral.notificationGraceEndsAt,
        graceEndsAt > nowSeconds, level < .deadlineReached,
        notifiedGraceEndsAt[id] != graceEndsAt
      {
        notifiedGraceEndsAt[id] = graceEndsAt
        // If the deadline also escalated on this poll, one notice covers both.
        emitted.append(Self.initialNotification(for: deferral, urgency: level.urgency, now: now))
      } else if escalated {
        emitted.append(Self.notification(for: deferral, level: level, now: now))
      }
    }
    return emitted
  }

  static func escalationLevel(
    for deferral: BrewMDMDaemonUpgradeDeferralSummary,
    nowSeconds: UInt64
  ) -> BrewMDMUpgradeDeferralEscalationLevel {
    switch deferral.state {
    case .deadlineStarted:
      return .deadlineStarted
    case .deadlineForced, .deadlineBlockedDetectionUnavailable:
      return .deadlineReached
    case .deferredBlockingProcess, .deferredQuietHours, .notificationGrace, .detectionUnavailable:
      break
    }
    guard let deadlineAt = deferral.deadlineAt else {
      return .initial
    }
    let remaining = deadlineAt > nowSeconds ? deadlineAt - nowSeconds : 0
    if remaining == 0 { return .deadlineReached }
    if remaining <= fifteenMinutesSeconds { return .fifteenMinutes }
    if remaining <= oneHourSeconds { return .oneHour }
    if remaining <= fourHoursSeconds { return .fourHours }
    if remaining <= oneDaySeconds { return .oneDay }
    return .initial
  }

  private static func notification(
    for deferral: BrewMDMDaemonUpgradeDeferralSummary,
    level: BrewMDMUpgradeDeferralEscalationLevel,
    now: Date
  ) -> BrewMDMCompanionNotification {
    let packageLabel = "\(deferral.targetIdentity) (\(deferral.targetVersion))"
    let title: String
    switch level {
    case .initial:
      return initialNotification(for: deferral, urgency: level.urgency, now: now)
    case .oneDay:
      title = "Upgrade due within 24 hours"
    case .fourHours:
      title = "Upgrade due within 4 hours"
    case .oneHour:
      title = "Upgrade due within 1 hour"
    case .fifteenMinutes:
      title = "Upgrade due within 15 minutes"
    case .deadlineReached:
      title = "Upgrade deadline reached"
    case .deadlineStarted:
      title = "Upgrade started after deadline"
    }
    let body = "\(guidance(for: deferral)) \(packageLabel)"
    return BrewMDMCompanionNotification(
      category: .operations,
      title: title,
      body: body,
      urgency: level.urgency,
      identifier: bannerID(deferral)
    )
  }

  private static func initialNotification(
    for deferral: BrewMDMDaemonUpgradeDeferralSummary,
    urgency: BrewMDMNotificationUrgency,
    now: Date
  ) -> BrewMDMCompanionNotification {
    let inGrace = deferral.state == .notificationGrace
      && deferral.notificationGraceEndsAt.map { TimeInterval($0) > now.timeIntervalSince1970 } == true
    let title = inGrace ? "Upgrade notice: \(deferral.targetIdentity)" : "Upgrade deferred: \(deferral.targetIdentity)"
    let prefix = inGrace ? "The notice period has begun. " : ""
    var body = "\(prefix)\(guidance(for: deferral)) \(deferral.targetIdentity) (\(deferral.targetVersion))."
    if let deadlineAt = deferral.deadlineAt {
      let countdown = BrewMDMNativePresentation.upgradeDeferralCountdown(deadlineAt: deadlineAt, now: now)
      body += " Deadline in \(countdown)."
    }
    return BrewMDMCompanionNotification(
      category: .operations, title: title, body: body, urgency: urgency, identifier: bannerID(deferral)
    )
  }

  private static func guidance(for deferral: BrewMDMDaemonUpgradeDeferralSummary) -> String {
    switch deferral.state {
    case .deferredBlockingProcess, .notificationGrace:
      "Save your work and quit the app if you have it open."
    case .deferredQuietHours:
      "The upgrade is waiting for quiet hours to end."
    case .detectionUnavailable, .deadlineBlockedDetectionUnavailable:
      "BrewMDM needs to check for running apps. If this continues, contact your administrator."
    case .deadlineForced:
      "Save your work. The upgrade can start even if the app is open."
    case .deadlineStarted:
      "The upgrade has started."
    }
  }
}

struct BrewMDMUpgradeDeferralPresentation: Equatable, Sendable {
  let title: String
  let stateTitle: String
  let detail: String
  let deadlineText: String?
  let symbol: String
  let tone: BrewMDMStatusTone
}

extension BrewMDMNativePresentation {
  static func upgradeDeferral(
    _ deferral: BrewMDMDaemonUpgradeDeferralSummary,
    now: Date
  ) -> BrewMDMUpgradeDeferralPresentation {
    let nowSeconds = UInt64(max(0, now.timeIntervalSince1970.rounded(.down)))
    let level = BrewMDMUpgradeDeferralNotificationTracker.escalationLevel(
      for: deferral,
      nowSeconds: nowSeconds
    )
    let stateTitle: String
    let symbol: String
    var detailParts: [String] = []
    switch deferral.state {
    case .deferredBlockingProcess:
      stateTitle = "Deferred"
      symbol = "clock.arrow.circlepath"
      if let count = deferral.observedBlockingProcessCount, count > 0 {
        let noun = count == 1 ? "running app" : "running apps"
        detailParts.append("Waiting for \(count) \(noun) to close.")
      } else {
        detailParts.append("Waiting for a running app to close.")
      }
    case .deferredQuietHours:
      stateTitle = "Quiet hours"
      symbol = "moon.zzz"
      detailParts.append("Deferred until quiet hours end.")
    case .notificationGrace:
      let ended = deferral.notificationGraceEndsAt.map { $0 <= nowSeconds } == true
      stateTitle = ended ? "Notice period ended" : "Notice period"
      symbol = "bell.badge"
      detailParts.append("Save your work and quit the app if you have it open.")
    case .detectionUnavailable:
      stateTitle = "Check unavailable"
      symbol = "exclamationmark.triangle"
      detailParts.append("Waiting until running apps can be checked.")
    case .deadlineBlockedDetectionUnavailable:
      stateTitle = "Deadline waiting"
      symbol = "exclamationmark.triangle"
      detailParts.append("Deadline passed; waiting for the running-app check to succeed.")
    case .deadlineForced:
      stateTitle = "Deadline passed"
      symbol = "clock.badge.exclamationmark"
      detailParts.append("Save your work. The upgrade can start even if the app is open.")
    case .deadlineStarted:
      stateTitle = "Started after deadline"
      symbol = "clock.arrow.circlepath"
      detailParts.append("Started after the deadline passed.")
    }
    if deferral.deferralCount > 0 {
      let noun = deferral.deferralCount == 1 ? "time" : "times"
      detailParts.append("Deferred \(deferral.deferralCount) \(noun).")
    }
    let deadlineText: String?
    if let deadlineAt = deferral.deadlineAt {
      if deferral.state == .deadlineStarted {
        deadlineText = "Deadline forced"
      } else if deadlineAt <= nowSeconds {
        deadlineText = "Deadline passed"
      } else {
        deadlineText = "Due in \(upgradeDeferralCountdown(deadlineAt: deadlineAt, now: now))"
      }
    } else {
      deadlineText = nil
    }
    let tone = toneForDeferral(state: deferral.state, level: level)
    return BrewMDMUpgradeDeferralPresentation(
      title: "\(deferral.targetIdentity) (\(deferral.targetVersion))",
      stateTitle: stateTitle,
      detail: detailParts.joined(separator: " "),
      deadlineText: deadlineText,
      symbol: symbol,
      tone: tone
    )
  }

  static func upgradeDeferralCountdown(deadlineAt: UInt64, now: Date) -> String {
    let nowSeconds = UInt64(max(0, now.timeIntervalSince1970.rounded(.down)))
    guard deadlineAt > nowSeconds else { return "0m" }
    let remaining = deadlineAt - nowSeconds
    let days = remaining / 86_400
    let hours = (remaining % 86_400) / 3_600
    let minutes = (remaining % 3_600) / 60
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 && minutes == 0 { return "\(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes)m" }
    return minutes == 0 ? "less than a minute" : "\(minutes)m"
  }

  private static func toneForDeferral(
    state: BrewMDMDaemonUpgradeDeferralState,
    level: BrewMDMUpgradeDeferralEscalationLevel
  ) -> BrewMDMStatusTone {
    switch state {
    case .deadlineStarted:
      return .accent
    case .deadlineForced, .deadlineBlockedDetectionUnavailable:
      return .ember
    case .deferredBlockingProcess, .deferredQuietHours, .notificationGrace, .detectionUnavailable:
      switch level {
      case .fifteenMinutes, .oneHour, .deadlineReached, .deadlineStarted:
        return .ember
      case .fourHours, .oneDay:
        return .warning
      case .initial:
        return state == .deferredQuietHours ? .neutral : .warning
      }
    }
  }
}
