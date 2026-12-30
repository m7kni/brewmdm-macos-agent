import AppKit
import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import SwiftUI
import Testing

@testable import BrewMDMApp

@MainActor
struct BrewMDMCompanionNoticesTests {
  @Test("posts each notice acknowledgement result, not background reads or display receipts")
  func noticeResultAnnouncements() async throws {
    let client = try NoticeClientFixture()
    var announcements: [String] = []
    let model = BrewMDMStatusViewModel(
      client: client, postResultAnnouncement: { announcements.append($0) },
      now: { Date(timeIntervalSince1970: 1_961_625_600) }
    ).notices
    await model.refresh()
    let id = try #require(model.packet?.messages.first?.id)
    await model.messageAppeared(id)
    #expect(announcements.isEmpty)

    await client.failNextAcknowledgement()
    await model.acknowledge(id)
    let failure = "Could not confirm acknowledgement. Try again."
    #expect(announcements == [failure], "User-triggered notice result did not post exactly once")
    await model.acknowledge(id)
    await model.acknowledge(id)
    await model.refresh()
    #expect(announcements == [failure, "Acknowledged."])
  }

  @Test("Only a confirmed acknowledgement withdraws the delivered banner")
  func withdrawAcknowledged() async throws {
    let client = try NoticeClientFixture()
    let center = NoticeCenterFixture(status: .authorized)
    let model = try Self.model(client: client, center: center)
    await model.refresh()
    let message = try #require(model.packet?.messages.first)
    await client.failNextAcknowledgement()
    await model.acknowledge(message.id)
    #expect(await center.withdrawn.isEmpty)
    await model.acknowledge(message.id)
    #expect(await center.withdrawn == ["administrator-message.\(message.id)"])
  }

  @Test("A fresh process removes obsolete reminders without clearing unrelated history")
  func withdrawObsolete() async {
    let center = NoticeCenterFixture(status: .authorized)
    let delivery = BrewMDMUserNotificationDelivery(center: center)
    await center.seed(["upgrade-deferral.old", "upgrade-deferral.live", "history"])
    await delivery.retainDelivered(prefix: "upgrade-deferral.", keeping: ["upgrade-deferral.live"])
    #expect(await center.withdrawn == ["upgrade-deferral.old"])
  }

  @Test("Only a complete query can retire a missing message after relaunch")
  func withdrawnAfterRelaunch() async throws {
    let center = NoticeCenterFixture(status: .authorized)
    await center.seed(["administrator-message.old", "history"])
    let client = try NoticeClientFixture()
    let model = try Self.model(client: client, center: center)
    await client.failQueries(1)
    await model.refresh()
    #expect(await center.withdrawn.isEmpty)
    await client.truncate(true)
    await model.refresh()
    #expect(await center.withdrawn.isEmpty)
    await client.truncate(false)
    await model.refresh()
    #expect(await center.withdrawn == ["administrator-message.old"])
  }

  @Test("An expired message in a delayed reply is never presented or receipted")
  func expiredReply() async throws {
    let center = NoticeCenterFixture(status: .authorized)
    let client = try NoticeClientFixture(expired: true)
    let model = try Self.model(client: client, center: center)
    await model.refresh()
    #expect(model.packet?.messages.isEmpty == true)
    #expect(await center.delivered.isEmpty)
    #expect(await client.events.isEmpty)
  }

  @Test("notice failures spread retries and a successful query restores the normal cadence")
  func noticeRecovery() async throws {
    let client = try NoticeClientFixture()
    let model = try Self.model(client: client, center: NoticeCenterFixture(status: .authorized))
    await client.failQueries(2)
    var delays: [Duration] = []
    await model.run(random: { 1 }) { delay in
      delays.append(delay)
      if delays.count == 3 { throw CancellationError() }
    }
    #expect(delays == [.seconds(120), .seconds(240), .seconds(60)])
    #expect(model.packet != nil)
  }

  @Test(
    "administrator text reaches the window and Notification Centre, then the user acknowledges it")
  func presentsAndAcknowledgesNotice() async throws {
    let client = try NoticeClientFixture()
    let center = NoticeCenterFixture(status: .authorized)
    let model = try Self.model(client: client, center: center)

    await model.refresh()
    let message = try #require(model.packet?.messages.first)
    #expect(message.title == "Maintenance tonight")
    #expect(message.body == "Save work before [midnight](https://example.invalid).")
    #expect(message.deadlineText == "Tonight at 23:00")
    let pending = try #require(model.packet?.pendingChanges)
    #expect(pending.osUpdates.first?.deadlineLocal == "2032-02-29T12:00:00")
    #expect(pending.operations.first?.packageIdentity == "example/fixtures/sample")
    #expect(pending.operations.first?.state == .queued)
    let banner = try #require(await center.delivered.first)
    #expect(banner.title == "Maintenance tonight")
    #expect(
      banner.body == "Save work before [midnight](https://example.invalid).\nTonight at 23:00")
    #expect(await client.events == [.displayed])
    #expect(model.acknowledgedIDs.isEmpty)

    await client.failNextAcknowledgement()
    await model.acknowledge(message.id)
    #expect(model.acknowledgementFailures.contains(message.id))
    #expect(!model.acknowledgedIDs.contains(message.id))
    await model.acknowledge(message.id)
    #expect(model.acknowledgedIDs.contains(message.id))
    #expect(!model.acknowledgementFailures.contains(message.id))

    await model.refresh()
    #expect(await center.delivered == [banner])
    #expect(await client.events == [.displayed, .acknowledged, .acknowledged])
    #expect(await client.acknowledgedMessage == message.id)
  }

  @Test("denied notifications do not count as a display, but appearing in the window does")
  func windowRecordsDisplayWhenBannersAreDenied() async throws {
    let client = try NoticeClientFixture()
    let center = NoticeCenterFixture(status: .denied)
    let model = try Self.model(client: client, center: center)

    await model.refresh()
    let message = try #require(model.packet?.messages.first)
    #expect(await client.events.isEmpty)
    #expect(await center.delivered.isEmpty)
    await model.messageAppeared(message.id)
    await model.messageAppeared(message.id)
    #expect(await client.events == [.displayed])
  }

  @Test("a clipped notice does not send a receipt until scrolled into view with banners denied")
  func clippedNoticeNeedsViewportExposure() async throws {
    let client = try NoticeClientFixture()
    let center = NoticeCenterFixture(status: .denied)
    let model = try Self.model(client: client, center: center)
    await model.refresh()
    let message = try #require(model.packet?.messages.first)
    let viewport = NoticeViewportFixture()
    let host = NSHostingView(rootView: NoticeViewport(model: model, fixture: viewport))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
      styleMask: [.borderless], backing: .buffered, defer: false)
    // Attach and lay out without ordering the window onto anyone's desktop.
    window.contentView = host
    defer { window.contentView = nil }
    host.layoutSubtreeIfNeeded()

    try await Self.waitForFixture { viewport.mounted }
    try #require(host.bounds.height > 0 && host.bounds.height < NoticeViewport.spacerHeight)
    // Let eager row tasks send any erroneous receipt while the viewport is still at the top.
    try await Task.sleep(for: .milliseconds(500))
    #expect(await client.events.isEmpty, "Clipped notice sent a receipt before scrolling")
    #expect(await center.delivered.isEmpty)

    viewport.position.scrollTo(y: NoticeViewport.spacerHeight)
    try await Self.waitForFixture { !(await client.events.isEmpty) }
    #expect(await client.events == [.displayed])
    #expect(await client.displayedMessage == message.id)
    #expect(model.acknowledgedIDs.isEmpty)
  }

  @Test("pressing the mounted notice acknowledges that notice and removes its button")
  func mountedPressAcknowledgesNotice() async throws {
    let client = try NoticeClientFixture()
    let center = NoticeCenterFixture(status: .denied)
    let model = try Self.model(client: client, center: center)
    await model.refresh()
    let message = try #require(model.packet?.messages.first)
    let viewport = NoticeViewportFixture()
    let host = NSHostingView(
      rootView: NoticeViewport(model: model, fixture: viewport).buttonStyle(NoticePressStyle()))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 480),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }
    host.layoutSubtreeIfNeeded()

    try await Self.waitForFixture { viewport.mounted }
    viewport.position.scrollTo(y: NoticeViewport.spacerHeight)
    try await Self.waitForFixture {
      host.layoutSubtreeIfNeeded()
      let displayed = await client.displayedMessage
      return displayed == message.id && Self.pressControls(in: host).count == 3
    }
    #expect(await client.events == [.displayed])
    #expect(model.acknowledgedIDs.isEmpty)

    // The single notice's button sits above Set up notifications and Refresh.
    let acknowledge = try #require(Self.pressControls(in: host).max {
      $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY
    })
    try #require(acknowledge.isEnabled)
    acknowledge.performClick(nil)
    try await Self.waitForFixture("Pressing Acknowledge did not send a receipt for this notice") {
      await client.acknowledgedMessage == message.id
    }
    #expect(await client.events == [.displayed, .acknowledged])
    try await Self.waitForFixture("The mounted notice did not remove the confirmed button") {
      host.layoutSubtreeIfNeeded()
      let remaining = Self.pressControls(in: host)
      return model.acknowledgedIDs.contains(message.id)
        && remaining.count == 2 && !remaining.contains { $0 === acknowledge }
    }
  }

  private static func pressControls(in view: NSView) -> [NoticePressControl] {
    if let control = view as? NoticePressControl { return [control] }
    return view.subviews.flatMap { pressControls(in: $0) }
  }

  private static func waitForFixture(
    _ failure: String = "Offscreen host did not mount or deliver the expected receipt",
    _ condition: @MainActor () async -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    while clock.now < deadline {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    try #require(await condition(), Comment(rawValue: failure))
  }

  private static func model(client: NoticeClientFixture, center: NoticeCenterFixture) throws
    -> BrewMDMNoticesModel
  {
    let defaults = try #require(
      UserDefaults(suiteName: "BrewMDMCompanionNoticesTests.\(UUID().uuidString)"))
    let notifications = BrewMDMUserNotificationDelivery(
      center: center, preferences: BrewMDMNotificationPreferences(defaults: defaults))
    return BrewMDMStatusViewModel(
      client: client, notifications: notifications, now: { Date(timeIntervalSince1970: 1_961_625_600) }
    ).notices
  }
}

@MainActor
private final class NoticeViewportFixture: ObservableObject {
  @Published var position = ScrollPosition(edge: .top)
  var mounted = false
}

private struct NoticeViewport: View {
  static let spacerHeight: CGFloat = 1_200
  let model: BrewMDMNoticesModel
  @ObservedObject var fixture: NoticeViewportFixture

  var body: some View {
    ScrollView {
      VStack {
        Color.clear.frame(height: Self.spacerHeight)
        BrewMDMNoticesView(model: model)
        Color.clear.frame(height: Self.spacerHeight)
      }
    }
    .scrollPosition($fixture.position)
    .task { fixture.mounted = true }
  }
}

// Render the original Button label and route a local AppKit press through the
// Button's mounted SwiftUI configuration. The runner needs no accessibility service.
private struct NoticePressStyle: PrimitiveButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background { NoticePressButton { configuration.trigger() } }
  }
}

private struct NoticePressButton: NSViewRepresentable {
  @Environment(\.isEnabled) private var isEnabled
  let trigger: @MainActor () -> Void

  func makeNSView(context: Context) -> NoticePressControl {
    let control = NoticePressControl(frame: .zero)
    control.title = ""
    control.setButtonType(.momentaryPushIn)
    control.target = control
    control.action = #selector(NoticePressControl.pressMountedSwiftUIButton(_:))
    return control
  }

  func updateNSView(_ control: NoticePressControl, context: Context) {
    control.trigger = trigger
    control.isEnabled = isEnabled
  }
}

@MainActor
private final class NoticePressControl: NSButton {
  var trigger: (@MainActor () -> Void)?

  @objc func pressMountedSwiftUIButton(_ sender: NSButton) {
    trigger?()
  }
}

private actor NoticeClientFixture: BrewMDMDaemonStatusRequesting, BrewMDMCompanionNoticesRequesting
{
  private let response: CompanionNoticesQueryResponseV1
  private var denyNextAcknowledgement = false
  private(set) var events: [CompanionNoticesReceiptEventV1] = []
  private(set) var displayedMessage: String?
  private(set) var acknowledgedMessage: String?

  init(expired: Bool = false) throws {
    let json = expired ? Self.packet.replacingOccurrences(of: "2032-", with: "2020-") : Self.packet
    response = try CompanionNoticesProtocolV1.decodeQueryResponse(Data(json.utf8))
  }

  func status() async throws -> BrewMDMDaemonStatusSnapshot { .init(state: .starting) }
  private var failures = 0
  private var truncated = false
  func truncate(_ value: Bool) { truncated = value }

  func failQueries(_ count: Int) { failures = count }

  func companionNotices() async throws -> CompanionNoticesQueryResponseV1 {
    if failures > 0 {
      failures -= 1
      throw URLError(.notConnectedToInternet)
    }
    if truncated {
      let partial = Self.packet.replacingOccurrences(of: #""messagesTruncated":false"#, with: #""messagesTruncated":true"#)
      return try CompanionNoticesProtocolV1.decodeQueryResponse(Data(partial.utf8))
    }
    return response
  }
  func failNextAcknowledgement() { denyNextAcknowledgement = true }

  func reportCompanionNotice(_ id: String, event: CompanionNoticesReceiptEventV1) async throws {
    events.append(event)
    if event == .displayed { displayedMessage = id }
    if event == .acknowledged {
      if denyNextAcknowledgement {
        denyNextAcknowledgement = false
        throw BrewMDMDaemonStatusClientError.connectionUnavailable
      }
      acknowledgedMessage = id
    }
  }

  // Same packet shape as the pinned companion-notices-v1 query response vector,
  // with a deadline label, literal markup-like text and a queued operation.
  private static let packet = """
    {"schemaVersion":1,"messages":[{
      "id":"11111111-1111-4111-8111-111111111111","title":"Maintenance tonight",
      "body":"Save work before [midnight](https://example.invalid).","deadlineText":"Tonight at 23:00",
      "sentAt":"2032-02-28T00:00:00Z","expiresAt":"2032-03-02T00:00:00Z","displayed":false,"acknowledged":false
    }],"messagesTruncated":false,"pendingChanges":{
      "osUpdateState":"known","osUpdates":[{"targetOsVersion":"99.1","targetBuildVersion":null,"deadlineLocal":"2032-02-29T12:00:00"}],
      "operations":[{"id":"22222222-2222-4222-8222-222222222222","action":"upgrade","packageKind":"formula",
      "packageIdentity":"example/fixtures/sample","state":"queued","notBefore":null,"expiresAt":"2032-03-02T00:00:00Z"}],
      "operationsTruncated":false
    }}
    """
}

private actor NoticeCenterFixture: BrewMDMNotificationCenterProviding {
  let status: BrewMDMNotificationAuthorization
  private var existing: Set<String> = []
  func seed(_ ids: Set<String>) { existing = ids }
  func deliveredIdentifiers() async -> Set<String> { existing }
  private(set) var withdrawn: Set<String> = []
  func withdraw(_ identifiers: Set<String>) async { withdrawn.formUnion(identifiers) }
  private(set) var delivered: [BrewMDMCompanionNotification] = []

  init(status: BrewMDMNotificationAuthorization) { self.status = status }
  func authorization() async -> BrewMDMNotificationAuthorization { status }
  func requestAuthorization() async throws -> Bool { false }
  func deliver(_ notification: BrewMDMCompanionNotification) async throws {
    delivered.append(notification)
  }
}
