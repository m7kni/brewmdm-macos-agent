import AppKit
import ApplicationServices
import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import SwiftUI
import Testing

@testable import BrewMDMApp

@MainActor
struct BrewMDMCompanionNoticesTests {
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

    // Ask AppKit for this test process's role to initialise SwiftUI's accessibility tree.
    let pid = ProcessInfo.processInfo.processIdentifier
    let accessibilityStatus = await Task.detached {
      let application = AXUIElementCreateApplication(pid)
      _ = AXUIElementSetMessagingTimeout(application, 2)
      var role: CFTypeRef?
      return AXUIElementCopyAttributeValue(application, kAXRoleAttribute as CFString, &role)
        .rawValue
    }.value

    let label = "Acknowledge message: Maintenance tonight"
    try await Self.waitForFixture(
      "Mounted Acknowledge button missing (application AX status \(accessibilityStatus))"
    ) {
      host.layoutSubtreeIfNeeded()
      return Self.noticeButton(in: host, labelled: label) != nil
    }
    let button = try #require(Self.noticeButton(in: host, labelled: label))
    // Send a real press to the mounted button without opening the window or posting desktop input.
    try #require(Self.press(button), "Mounted Acknowledge button refused its press")
    try await Self.waitForFixture("Pressing Acknowledge did not send a receipt for this notice") {
      await client.acknowledgedMessage == message.id
    }
    #expect(await client.events == [.displayed, .acknowledged])
    try await Self.waitForFixture("The mounted notice did not confirm acknowledgement") {
      host.layoutSubtreeIfNeeded()
      return model.acknowledgedIDs.contains(message.id)
        && Self.noticeButton(in: host, labelled: label) == nil
        && Self.noticeButton(in: host, labelled: "Set up notifications") != nil
    }
  }

  // SwiftUI can expose virtual children through AppKit's selectors without declaring
  // NSAccessibilityProtocol conformance on the backing objects.
  private static func noticeButton(in root: NSObject, labelled label: String) -> NSObject? {
    let childrenSelector = #selector(NSAccessibilityProtocol.accessibilityChildren)
    let roleSelector = #selector(NSAccessibilityProtocol.accessibilityRole)
    let labelSelector = #selector(NSAccessibilityProtocol.accessibilityLabel)
    let titleSelector = #selector(NSAccessibilityProtocol.accessibilityTitle)
    var pending = [root]
    var visited = Set<ObjectIdentifier>()
    while let element = pending.popLast() {
      guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
      if accessibilityAttribute(roleSelector, of: element) as? String == NSAccessibility.Role.button.rawValue,
        accessibilityAttribute(labelSelector, of: element) as? String == label
          || accessibilityAttribute(titleSelector, of: element) as? String == label
      {
        return element
      }
      let children = accessibilityAttribute(childrenSelector, of: element) as? [NSObject] ?? []
      pending.append(contentsOf: children)
    }
    return nil
  }

  private static func accessibilityAttribute(_ selector: Selector, of element: NSObject) -> Any? {
    guard element.responds(to: selector) else { return nil }
    return element.perform(selector)?.takeUnretainedValue()
  }

  private static func press(_ element: NSObject) -> Bool {
    let selector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
    guard element.responds(to: selector) else { return false }
    typealias PressImplementation = @convention(c) (AnyObject, Selector) -> Bool
    let implementation = unsafeBitCast(element.method(for: selector), to: PressImplementation.self)
    return implementation(element, selector)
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
    return BrewMDMStatusViewModel(client: client, notifications: notifications).notices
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

private actor NoticeClientFixture: BrewMDMDaemonStatusRequesting, BrewMDMCompanionNoticesRequesting
{
  private let response: CompanionNoticesQueryResponseV1
  private var denyNextAcknowledgement = false
  private(set) var events: [CompanionNoticesReceiptEventV1] = []
  private(set) var displayedMessage: String?
  private(set) var acknowledgedMessage: String?

  init() throws {
    response = try CompanionNoticesProtocolV1.decodeQueryResponse(Data(Self.packet.utf8))
  }

  func status() async throws -> BrewMDMDaemonStatusSnapshot { .init(state: .starting) }
  func companionNotices() async throws -> CompanionNoticesQueryResponseV1 { response }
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
  private(set) var delivered: [BrewMDMCompanionNotification] = []

  init(status: BrewMDMNotificationAuthorization) { self.status = status }
  func authorization() async -> BrewMDMNotificationAuthorization { status }
  func requestAuthorization() async throws -> Bool { false }
  func deliver(_ notification: BrewMDMCompanionNotification) async throws {
    delivered.append(notification)
  }
}
