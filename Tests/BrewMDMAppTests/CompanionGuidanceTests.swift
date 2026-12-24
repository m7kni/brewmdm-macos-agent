import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMApp

@Suite("Companion guidance")
struct CompanionGuidanceTests {
  @Test("The permission prompt describes each notification category")
  func notificationScope() {
    for category in BrewMDMNotificationCategory.allCases {
      let topics = switch category {
      case .status: ["enrollment", "compliance"]
      case .operations: ["software changes", "upgrade reminders"]
      case .requests: ["software requests"]
      case .updates: ["agent updates"]
      case .administratorMessages: ["administrator messages"]
      }
      for topic in topics {
        #expect(BrewMDMFirstRunCopy.notificationExplanation.lowercased().contains(topic))
      }
    }
  }

  @Test("The approval code expires at the boundary even without a new daemon reply")
  func approvalExpiry() {
    let expiry: UInt64 = 1_800_000_000
    let now = Date(timeIntervalSince1970: TimeInterval(expiry))
    let code = "01HJKMNP"
    let presentation = BrewMDMEnrollmentPresentation(
      locatorCode: code, verificationURI: "https://example.org/", expiresAt: expiry, locatorRotated: false
    )
    #expect(presentation.currentCode(at: now.addingTimeInterval(-1)) == code)
    #expect(presentation.currentCode(at: now) == nil)
    #expect(presentation.currentCode(at: now.addingTimeInterval(1)) == nil)
    #expect(BrewMDMEnrollmentAccessibility.label(
      code: code, expiresAt: expiry, now: now.addingTimeInterval(-1)
    ).contains(BrewMDMEnrollmentAccessibility.spelledOut(code)))
    #expect(BrewMDMEnrollmentAccessibility.label(
      code: code, expiresAt: expiry, now: now
    ) == BrewMDMEnrollmentAccessibility.expiredAnnouncement)
  }

  @Test("Local status distinguishes the last check from current policy")
  func lastCheck() throws {
    let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: 1_700_000_000, compliance: .compliant, activeOperation: nil, recentOperation: nil
    )
    for surface in [BrewMDMStatusSurface.window, .popover] {
      let healthy = BrewMDMNativePresentation.hero(status: .enrolled, snapshot: snapshot, surface: surface)
      #expect(healthy.detail.contains("last check"))
      let unavailable = BrewMDMNativePresentation.hero(status: .unavailable, snapshot: snapshot, surface: surface)
      #expect(!unavailable.detail.contains("still enforced"))
      #expect(unavailable.detail.contains("administrator"))
    }
  }

  @Test("Check-ins include the local date on both sides of midnight")
  func localCheckIn() throws {
    let midnight: UInt64 = 1_704_067_200
    for offset in [-8, 9] {
      let zone = try #require(TimeZone(secondsFromGMT: offset * 3_600))
      var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
      style.timeZone = zone
      let stamp = BrewMDMNativePresentation.checkInText(midnight, timeZone: zone)
      #expect(stamp == Date(timeIntervalSince1970: TimeInterval(midnight)).formatted(style))
      #expect(stamp != BrewMDMNativePresentation.checkInText(midnight - 86_400, timeZone: zone))
    }
  }

  @Test("Upgrade reminders distinguish quiet hours, an unknown app state and a running app")
  func upgradeGuidance() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func reminder(_ state: BrewMDMDaemonUpgradeDeferralState, seconds: UInt64) throws -> BrewMDMCompanionNotification {
      let summary = try BrewMDMDaemonUpgradeDeferralSummary(
        presentationID: UUID(), targetKind: .cask, targetIdentity: "homebrew/cask/fixture-editor",
        targetVersion: "2.1.0", state: state, deadlineDisposition: .notReached,
        deadlineAt: 1_800_000_000 + seconds,
        observedBlockingProcessCount: state == .deferredBlockingProcess ? 1 : nil,
        notificationGraceEndsAt: state == .notificationGrace ? 1_800_000_000 : nil,
        observedAt: 1_799_999_900
      )
      var tracker = BrewMDMUpgradeDeferralNotificationTracker()
      return try #require(tracker.notifications(for: [summary], now: now).first)
    }
    let quiet = try reminder(.deferredQuietHours, seconds: 7_200)
    #expect(quiet.body.contains("quiet hours"))
    #expect(!quiet.body.contains("Close"))
    let blocked = try reminder(.detectionUnavailable, seconds: 1)
    #expect(blocked.title == "Upgrade due within 15 minutes")
    #expect(blocked.body.contains("check"))
    #expect(!blocked.body.contains("automatically"))
    let open = try reminder(.deferredBlockingProcess, seconds: 900)
    #expect(open.body.contains("Save your work"))
    #expect(open.body.contains("if you have it open"))
    let late = try reminder(.notificationGrace, seconds: 0)
    #expect(late.title == "Upgrade deadline reached")
    #expect(!late.body.contains("15-minute"))
    #expect(BrewMDMNativePresentation.upgradeDeferralCountdown(deadlineAt: 1_800_003_600, now: now) == "1h")
  }

  @Test("The notification title gives the outcome even when the name is truncated")
  func unsuccessfulOperations() throws {
    let previous = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil, compliance: .compliant, activeOperation: nil, recentOperation: nil
    )
    let outcomes: [(BrewMDMDaemonOperationState, String)] = [
      (.failed, "Removal failed"), (.cancelled, "Removal cancelled"),
      (.denied, "Removal denied by policy"), (.expired, "Removal expired"),
    ]
    for (state, title) in outcomes {
      let operation = try BrewMDMDaemonOperationSummary(
        presentationID: UUID(), operation: .uninstall, targetKind: .formula,
        targetIdentity: "homebrew/core/" + String(repeating: "a", count: 64),
        state: state, finishedAt: 1_785_751_800
      )
      let current = try BrewMDMDaemonStatusSnapshot.enrolled(
        lastCheckInAt: nil, compliance: .compliant, activeOperation: nil, recentOperation: operation,
        operationHistory: [operation]
      )
      let notice = try #require(BrewMDMNotificationTransition.notifications(previous: previous, current: current).first)
      #expect(notice.title == title)
      #expect(notice.body.hasPrefix("Check Activity"))
      #expect(notice.body.contains(operation.targetIdentity))
    }
  }
}
