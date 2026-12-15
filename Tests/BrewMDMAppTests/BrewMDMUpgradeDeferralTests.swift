import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Synchronization
import Testing

@testable import BrewMDMApp

@Suite("Companion upgrade deferral display and escalating notifications")
struct BrewMDMUpgradeDeferralTests {
  @Test("escalates notifications monotonically as the deadline approaches and deduplicates repeated polls")
  func escalatesNotificationsAcrossDeadlineThresholds() throws {
    let deadline: UInt64 = 1_800_200_000
    let deferralID = UUID(uuidString: "10000000-0000-4000-8000-000000000041")!
    var tracker = BrewMDMUpgradeDeferralNotificationTracker()

    let initial = try makeDeferral(
      id: deferralID,
      state: .deferredBlockingProcess,
      disposition: .notReached,
      deadlineAt: deadline,
      deferralCount: 1,
      observation: (blockingProcessCount: 1, at: deadline - 200_000)
    )

    // >24h remaining -> initial standard notification, deduplicated on repeat poll.
    let stage0 = tracker.notifications(
      for: [initial],
      now: Date(timeIntervalSince1970: TimeInterval(deadline - 100_000))
    )
    #expect(stage0.count == 1)
    #expect(stage0[0].category == .operations)
    #expect(stage0[0].urgency == .standard)
    #expect(stage0[0].title.contains("Upgrade deferred"))
    #expect(
      tracker.notifications(
        for: [initial],
        now: Date(timeIntervalSince1970: TimeInterval(deadline - 95_000))
      ).isEmpty
    )

    // <=24h remaining -> oneDay standard notification.
    let stage1 = tracker.notifications(
      for: [initial],
      now: Date(timeIntervalSince1970: TimeInterval(deadline - 80_000))
    )
    #expect(stage1.count == 1)
    #expect(stage1[0].urgency == .standard)
    #expect(stage1[0].title == "Upgrade due within 24 hours")

    // <=4h remaining -> fourHours standard notification.
    let stage2 = tracker.notifications(
      for: [initial],
      now: Date(timeIntervalSince1970: TimeInterval(deadline - 10_000))
    )
    #expect(stage2.count == 1)
    #expect(stage2[0].urgency == .standard)
    #expect(stage2[0].title == "Upgrade due within 4 hours")

    // <=1h remaining -> oneHour time-sensitive notification.
    let stage3 = tracker.notifications(
      for: [initial],
      now: Date(timeIntervalSince1970: TimeInterval(deadline - 3_000))
    )
    #expect(stage3.count == 1)
    #expect(stage3[0].urgency == .timeSensitive)
    #expect(stage3[0].title == "Upgrade due within 1 hour")

    // <=15m remaining -> fifteenMinutes time-sensitive notification.
    let stage4 = tracker.notifications(
      for: [initial],
      now: Date(timeIntervalSince1970: TimeInterval(deadline - 600))
    )
    #expect(stage4.count == 1)
    #expect(stage4[0].urgency == .timeSensitive)
    #expect(stage4[0].title == "Upgrade due in 15 minutes")

    // Deadline forced -> deadlineReached time-sensitive notification.
    let forced = try makeDeferral(
      id: deferralID,
      state: .deadlineForced,
      disposition: .forced,
      deadlineAt: deadline,
      deferralCount: 5,
      observation: (blockingProcessCount: 1, at: deadline + 5)
    )
    let stage5 = tracker.notifications(
      for: [forced],
      now: Date(timeIntervalSince1970: TimeInterval(deadline + 5))
    )
    #expect(stage5.count == 1)
    #expect(stage5[0].urgency == .timeSensitive)
    #expect(stage5[0].title == "Upgrade applying after deadline")

    // Post-deadline start confirmation -> deadlineStarted time-sensitive notification.
    let applied = try makeDeferral(
      id: deferralID,
      state: .deadlineStarted,
      disposition: .forced,
      deadlineAt: deadline,
      deferralCount: 5,
      observation: (blockingProcessCount: 1, at: deadline + 10)
    )
    let stage6 = tracker.notifications(
      for: [applied],
      now: Date(timeIntervalSince1970: TimeInterval(deadline + 10))
    )
    #expect(stage6.count == 1)
    #expect(stage6[0].urgency == .timeSensitive)
    #expect(stage6[0].title == "Upgrade started after deadline")
    #expect(
      tracker.notifications(
        for: [applied],
        now: Date(timeIntervalSince1970: TimeInterval(deadline + 20))
      ).isEmpty
    )

    // Clearing the deferral forgets its tracking entry cleanly.
    #expect(tracker.notifications(for: [], now: Date(timeIntervalSince1970: TimeInterval(deadline + 30))).isEmpty)
  }

  @Test("view model surfaces deferral state, updates menu bar tone, and delivers escalating notifications on refresh")
  @MainActor
  func viewModelSurfacesDeferralStateAndNotifications() async throws {
    let deadline: UInt64 = 1_800_010_000
    let deferralID = UUID(uuidString: "10000000-0000-4000-8000-000000000042")!
    let clock = MutableClock(timestamp: deadline - 20_000)

    let deferredSnapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: deadline - 20_000,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil,
      upgradeDeferrals: [
        try makeDeferral(
          id: deferralID,
          state: .deferredBlockingProcess,
          disposition: .notReached,
          deadlineAt: deadline,
          deferralCount: 2,
          observation: (blockingProcessCount: 1, at: deadline - 20_000)
        ),
      ]
    )
    let forcedSnapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: deadline + 5,
      compliance: .compliant,
      activeOperation: nil,
      recentOperation: nil,
      upgradeDeferrals: [
        try makeDeferral(
          id: deferralID,
          state: .deadlineForced,
          disposition: .forced,
          deadlineAt: deadline,
          deferralCount: 4,
          observation: (blockingProcessCount: 1, at: deadline + 5)
        ),
      ]
    )

    let client = SequencedStatusClient(snapshots: [deferredSnapshot, forcedSnapshot])
    let recorder = DeferralNotificationRecorder()
    let model = BrewMDMStatusViewModel(
      client: client,
      notifications: recorder,
      now: { Date(timeIntervalSince1970: TimeInterval(clock.current())) }
    )

    await model.refresh()

    #expect(model.upgradeDeferrals.count == 1)
    #expect(model.activeUpgradeDeferrals.count == 1)
    #expect(model.menuBarPresentation.symbol == "clock.arrow.circlepath")
    #expect(model.diagnosticsText.contains("upgradeDeferralCount: 1"))

    clock.set(deadline + 5)
    await model.refresh()

    #expect(model.menuBarPresentation.symbol == "clock.badge.exclamationmark")
    let delivered = await recorder.delivered
    #expect(delivered.count == 2)
    #expect(delivered[0].urgency == .standard)
    #expect(delivered[0].title == "Upgrade due within 24 hours")
    #expect(delivered[1].urgency == .timeSensitive)
    #expect(delivered[1].title == "Upgrade applying after deadline")
  }

  @Test("entering grace after quiet hours delivers one notice without suppressing later deadline escalation")
  @MainActor
  func viewModelNotifiesWhenGraceBeginsAfterQuietHours() async throws {
    let graceStart: UInt64 = 1_800_000_000
    let deadline = graceStart + 1_200
    let id = UUID()
    let clock = MutableClock(timestamp: graceStart - 60)

    let quiet = try makeDeferral(
      id: id,
      state: .deferredQuietHours,
      disposition: .notReached,
      deadlineAt: deadline,
      deferralCount: 0,
      observation: (blockingProcessCount: 1, at: graceStart - 60)
    )
    let grace = try makeDeferral(
      id: id,
      state: .notificationGrace,
      disposition: .notReached,
      deadlineAt: deadline,
      deferralCount: 0,
      observation: (blockingProcessCount: 1, at: graceStart),
      graceEndsAt: graceStart + 900
    )
    let snapshots = try [quiet, grace].map { deferral in
      try BrewMDMDaemonStatusSnapshot.enrolled(
        lastCheckInAt: deferral.observedAt,
        compliance: .compliant,
        activeOperation: nil,
        recentOperation: nil,
        upgradeDeferrals: [deferral]
      )
    }
    let recorder = DeferralNotificationRecorder()
    let model = BrewMDMStatusViewModel(
      client: SequencedStatusClient(snapshots: snapshots),
      notifications: recorder,
      now: { Date(timeIntervalSince1970: TimeInterval(clock.current())) },
      installedAgentVersion: { nil }
    )

    await model.refresh()
    #expect(await recorder.delivered.count == 1)

    // The deadline remains in the same escalation band when quiet hours end.
    clock.set(graceStart)
    await model.refresh()
    try #require(await recorder.delivered.count == 2)
    let notice = await recorder.delivered[1]
    #expect(notice.category == .operations)
    #expect(notice.body.contains("notice period"))
    clock.set(graceStart + 30)
    await model.refresh()
    #expect(await recorder.delivered.count == 2)

    clock.set(deadline - 600)
    await model.refresh()
    let delivered = await recorder.delivered
    try #require(delivered.count == 3)
    #expect(delivered[2].title == "Upgrade due in 15 minutes")
    #expect(delivered.filter { $0.body.contains("notice period") } == [notice])
  }

  @Test("native presentation maps every deferral state and escalates tone near deadline")
  func presentationCoversEveryDeferralState() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let blocking = try makeDeferral(
      state: .deferredBlockingProcess,
      disposition: .notReached,
      deadlineAt: 1_800_001_800,
      deferralCount: 2,
      observation: (blockingProcessCount: 2, at: 1_800_000_000)
    )
    let blockingPresentation = BrewMDMNativePresentation.upgradeDeferral(blocking, now: now)
    #expect(blockingPresentation.stateTitle == "Deferred")
    #expect(blockingPresentation.tone == .ember)
    #expect(blockingPresentation.detail.contains("2 running apps"))
    #expect(blockingPresentation.detail.contains("Deferred 2 times."))
    #expect(blockingPresentation.deadlineText == "Due in 30m")

    let quiet = try makeDeferral(
      state: .deferredQuietHours,
      disposition: .notReached,
      deadlineAt: nil,
      deferralCount: 0,
      observation: (blockingProcessCount: 0, at: 1_800_000_000)
    )
    let quietPresentation = BrewMDMNativePresentation.upgradeDeferral(quiet, now: now)
    #expect(quietPresentation.stateTitle == "Quiet hours")
    #expect(quietPresentation.tone == .neutral)
    #expect(quietPresentation.deadlineText == nil)

    let grace = try makeDeferral(
      state: .notificationGrace,
      disposition: .notReached,
      deadlineAt: nil,
      deferralCount: 0,
      observation: (blockingProcessCount: 1, at: 1_800_000_000)
    )
    #expect(BrewMDMNativePresentation.upgradeDeferral(grace, now: now).stateTitle == "Notice period")

    let applied = try makeDeferral(
      state: .deadlineStarted,
      disposition: .forced,
      deadlineAt: 1_799_999_900,
      deferralCount: 3,
      observation: (blockingProcessCount: 1, at: 1_800_000_000)
    )
    let appliedPresentation = BrewMDMNativePresentation.upgradeDeferral(applied, now: now)
    #expect(appliedPresentation.stateTitle == "Started after deadline")
    #expect(appliedPresentation.deadlineText == "Deadline forced")
    #expect(appliedPresentation.tone == .accent)
  }

  private func makeDeferral(
    id: UUID = UUID(),
    state: BrewMDMDaemonUpgradeDeferralState,
    disposition: BrewMDMDaemonUpgradeDeadlineDisposition,
    deadlineAt: UInt64?,
    deferralCount: UInt64,
    observation: (blockingProcessCount: UInt64?, at: UInt64),
    graceEndsAt: UInt64? = nil
  ) throws -> BrewMDMDaemonUpgradeDeferralSummary {
    try BrewMDMDaemonUpgradeDeferralSummary(
      presentationID: id,
      targetKind: .cask,
      targetIdentity: "homebrew/cask/fixture-editor",
      targetVersion: "2.1.0",
      state: state,
      deadlineDisposition: disposition,
      deadlineAt: deadlineAt,
      deferralCount: deferralCount,
      observedBlockingProcessCount: observation.blockingProcessCount,
      notificationGraceEndsAt: graceEndsAt,
      observedAt: observation.at
    )
  }
}

private final class MutableClock: Sendable {
  private let value: Mutex<UInt64>

  init(timestamp: UInt64) {
    value = Mutex(timestamp)
  }

  func current() -> UInt64 {
    value.withLock { $0 }
  }

  func set(_ next: UInt64) {
    value.withLock { $0 = next }
  }
}

private actor SequencedStatusClient: BrewMDMDaemonStatusRequesting {
  private var remaining: [BrewMDMDaemonStatusSnapshot]

  init(snapshots: [BrewMDMDaemonStatusSnapshot]) {
    remaining = snapshots
  }

  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    guard !remaining.isEmpty else {
      throw BrewMDMDaemonStatusClientError.connectionUnavailable
    }
    return remaining.count == 1 ? remaining[0] : remaining.removeFirst()
  }
}

private actor DeferralNotificationRecorder: BrewMDMNotificationDelivering {
  private(set) var delivered: [BrewMDMCompanionNotification] = []

  func prepare() async {}

  func deliver(_ notification: BrewMDMCompanionNotification) async {
    delivered.append(notification)
  }
}
