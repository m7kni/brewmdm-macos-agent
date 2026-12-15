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
    let body: String
    switch level {
    case .initial:
      return initialNotification(for: deferral, urgency: level.urgency, now: now)
    case .oneDay:
      title = "Upgrade due within 24 hours"
      body = "\(packageLabel) is still waiting. Close the running app before the deadline."
    case .fourHours:
      title = "Upgrade due within 4 hours"
      body = "\(packageLabel) must be applied within 4 hours. Close the running app to upgrade now."
    case .oneHour:
      title = "Upgrade due within 1 hour"
      body = "\(packageLabel) will be applied at the next opportunity in less than 1 hour."
    case .fifteenMinutes:
      title = "Upgrade due in 15 minutes"
      body = "Save your work. \(packageLabel) will be applied automatically once the deadline passes."
    case .deadlineReached:
      if deferral.state == .deadlineBlockedDetectionUnavailable {
        title = "Upgrade deadline reached"
        body = "\(packageLabel) passed its deadline and is waiting for the app check to succeed."
      } else {
        title = "Upgrade applying after deadline"
        body = "The deadline for \(packageLabel) has passed. BrewMDM will apply it at the next opportunity."
      }
    case .deadlineStarted:
      title = "Upgrade started after deadline"
      body = "\(packageLabel) started after its deadline passed."
    }
    return BrewMDMCompanionNotification(
      category: .operations,
      title: title,
      body: body,
      urgency: level.urgency
    )
  }

  private static func initialNotification(
    for deferral: BrewMDMDaemonUpgradeDeferralSummary,
    urgency: BrewMDMNotificationUrgency,
    now: Date
  ) -> BrewMDMCompanionNotification {
    let title = deferral.state == .notificationGrace
      ? "Upgrade notice: \(deferral.targetIdentity)"
      : "Upgrade deferred: \(deferral.targetIdentity)"
    var body = "\(deferral.targetIdentity) (\(deferral.targetVersion)): \(initialReason(for: deferral))"
    if let deadlineAt = deferral.deadlineAt {
      let countdown = BrewMDMNativePresentation.upgradeDeferralCountdown(deadlineAt: deadlineAt, now: now)
      body += " Deadline in \(countdown)."
    }
    return BrewMDMCompanionNotification(category: .operations, title: title, body: body, urgency: urgency)
  }

  private static func initialReason(
    for deferral: BrewMDMDaemonUpgradeDeferralSummary
  ) -> String {
    switch deferral.state {
    case .deferredBlockingProcess:
      return "waiting for a running app to close."
    case .deferredQuietHours:
      return "deferred during quiet hours."
    case .notificationGrace:
      return "applying after a 15-minute notice period unless you close the app sooner."
    case .detectionUnavailable, .deadlineBlockedDetectionUnavailable:
      return "waiting until running apps can be checked."
    case .deadlineForced:
      return "deadline passed; applying at the next opportunity."
    case .deadlineStarted:
      return "started after the deadline passed."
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
      stateTitle = "Notice period"
      symbol = "bell.badge"
      detailParts.append("Applying after the 15-minute notice period.")
    case .detectionUnavailable:
      stateTitle = "Check unavailable"
      symbol = "exclamationmark.triangle"
      detailParts.append("Waiting until running apps can be checked.")
    case .deadlineBlockedDetectionUnavailable:
      stateTitle = "Deadline waiting"
      symbol = "exclamationmark.triangle"
      detailParts.append("Deadline passed; waiting for the running-app check to succeed.")
    case .deadlineForced:
      stateTitle = "Applying after deadline"
      symbol = "clock.badge.exclamationmark"
      detailParts.append("Deadline passed. Applying at the next opportunity.")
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
    let minutes = max(1, (remaining % 3_600) / 60)
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes)m" }
    return "\(minutes)m"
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
