import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Synchronization
import Testing

@testable import BrewMDMApp

@Suite("Companion notice presentation")
@MainActor
struct BrewMDMNoticesModelTests {
  @Test("a literal alert is delivered once, but display and acknowledgement require separate presentation events")
  func presentsThenAcknowledges() async throws {
    let message = Self.message(expiresAt: .distantFuture)
    let client = NoticesClientFixture(Self.snapshot(message))
    let center = NoticeCenterFixture()
    let suite = "BrewMDMNoticesTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let delivery = BrewMDMUserNotificationDelivery(center: center, preferences: .init(defaults: defaults))
    let model = BrewMDMNoticesModel(client: client, notifications: delivery)

    await model.refresh()
    await model.refresh()
    #expect(model.snapshot?.messages == [message])
    #expect(await center.alerts == [message])
    #expect(await client.events.isEmpty)

    model.setVisibility(message.id, isVisible: false)
    await model.flushVisibleReceipts()
    #expect(await client.events.isEmpty)
    model.setVisibility(message.id, isVisible: true)
    await model.flushVisibleReceipts()
    #expect(model.snapshot?.messages.first?.displayed == true)
    #expect(model.snapshot?.messages.first?.acknowledged == false)
    #expect(await client.events == [.init(handle: message.id, acknowledge: false)])

    await model.acknowledge(message.id)
    await model.acknowledge(message.id)
    #expect(model.snapshot?.messages.first?.acknowledged == true)
    #expect(await client.events == [.init(handle: message.id, acknowledge: false), .init(handle: message.id, acknowledge: true)])
    #expect(await center.removed == [message.id])

    await client.refuseQueries()
    await model.refresh()
    #expect(model.snapshot == nil)
  }

  @Test("notification permission does not gate the window, and expiry drops stale acknowledgement targets")
  func expiresWithoutNotificationPermission() async throws {
    let instant = Date()
    let message = Self.message(expiresAt: instant.addingTimeInterval(600))
    let clock = Mutex(instant)
    let client = NoticesClientFixture(Self.snapshot(message))
    let center = NoticeCenterFixture(status: .denied)
    let suite = "BrewMDMNoticesTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = BrewMDMNoticesModel(
      client: client, notifications: BrewMDMUserNotificationDelivery(center: center, preferences: .init(defaults: defaults)),
      now: { clock.withLock { $0 } }
    )
    await model.refresh()
    #expect(model.snapshot?.messages == [message])
    #expect(await center.alerts.isEmpty)
    #expect(await center.authorizationRequests == 0)

    clock.withLock { $0 = message.expiresAt }
    await model.acknowledge(message.id)
    await model.refresh()
    #expect(model.snapshot?.messages == [])
    #expect(await client.events.isEmpty)
  }

  private static func message(expiresAt: Date) -> BrewMDMNoticeSnapshot.Message {
    .init(handle: UUID(), wire: .init(
      id: "11111111-1111-4111-8111-111111111111", title: "Synthetic notice", body: "**Plain** <sample>",
      deadlineText: "Before lunch", sentAt: "2032-02-28T00:00:00Z", expiresAt: "2032-03-02T00:00:00Z",
      displayed: false, acknowledged: false
    ), expiry: expiresAt)
  }

  private static func snapshot(_ message: BrewMDMNoticeSnapshot.Message) -> BrewMDMNoticeSnapshot {
    .init(messages: [message], wire: .init(
      schemaVersion: 1, messages: [], messagesTruncated: false,
      pendingChanges: .init(osUpdateState: .notEnrolled, osUpdates: [], operations: [], operationsTruncated: false)
    ))
  }
}

private actor NoticesClientFixture: BrewMDMNoticeRequesting {
  struct Event: Equatable {
    let handle: UUID
    let acknowledge: Bool
  }

  private let snapshot: BrewMDMNoticeSnapshot
  private var refusing = false
  private(set) var events: [Event] = []

  init(_ snapshot: BrewMDMNoticeSnapshot) { self.snapshot = snapshot }

  func notices() async throws -> BrewMDMNoticeSnapshot {
    if refusing { throw BrewMDMDaemonStatusClientError.connectionUnavailable }
    return snapshot
  }

  func noticeReceipt(_ handle: UUID, acknowledge: Bool) async throws -> BrewMDMNoticeReceipt {
    events.append(.init(handle: handle, acknowledge: acknowledge))
    return .init(handle: handle, acknowledged: acknowledge)
  }

  func refuseQueries() { refusing = true }
}

private actor NoticeCenterFixture: BrewMDMNotificationCenterProviding {
  let status: BrewMDMNotificationAuthorization
  private(set) var alerts: [BrewMDMNoticeSnapshot.Message] = []
  private(set) var removed: [UUID] = []
  private(set) var authorizationRequests = 0

  init(status: BrewMDMNotificationAuthorization = .authorized) { self.status = status }

  func authorization() async -> BrewMDMNotificationAuthorization { status }
  func requestAuthorization() async throws -> Bool { authorizationRequests += 1; return false }
  func deliver(_: BrewMDMCompanionNotification) async throws {}
  func deliverNotice(_ message: BrewMDMNoticeSnapshot.Message) async throws { alerts.append(message) }
  func removeNotices(_ handles: [UUID]) async { removed += handles }
}
