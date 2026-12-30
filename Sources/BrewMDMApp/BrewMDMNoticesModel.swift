import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import SwiftUI

@MainActor
final class BrewMDMNoticesModel: ObservableObject {
  static let acknowledgedText = "Acknowledged"
  static let acknowledgementFailureText = "Could not confirm acknowledgement. Try again."

  @Published private(set) var packet: CompanionNoticesQueryResponseV1?
  @Published private(set) var isRefreshing = false
  @Published private(set) var acknowledgementInFlight: Set<String> = []
  @Published private(set) var acknowledgementFailures: Set<String> = []
  @Published private(set) var acknowledgedIDs: Set<String> = []
  private(set) var isPreparingNotifications = false

  private let client: (any BrewMDMCompanionNoticesRequesting)?
  private let notifications: any BrewMDMNotificationDelivering
  private let postResultAnnouncement: BrewMDMResultAnnouncementPoster
  private let now: @Sendable () -> Date
  private var expiries: [String: Date] = [:]
  private var presentedIDs: Set<String> = []
  private var postedIDs: Set<String> = []
  private var displayedIDs: Set<String> = []
  private var displayReportsInFlight: Set<String> = []

  init(
    client: (any BrewMDMCompanionNoticesRequesting)?,
    notifications: any BrewMDMNotificationDelivering,
    postResultAnnouncement: @escaping BrewMDMResultAnnouncementPoster,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.now = now
    self.client = client
    self.notifications = notifications
    self.postResultAnnouncement = postResultAnnouncement
  }

  func run(
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
    sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0, tolerance: .seconds(3)) }
  ) async {
    guard client != nil else { return }
    // This is a network poll, separate from the faster local status reads.
    var retry = BackgroundPollBackoff(floor: 60, random: random)
    while !Task.isCancelled {
      await refresh()
      let delay: Duration
      if packet == nil && !isRefreshing {
        delay = retry.failure()
      } else {
        retry.reset()
        delay = .seconds(60)
      }
      do { try await sleep(delay) } catch { return }
    }
  }

  func prepareNotifications() async {
    guard !isPreparingNotifications else { return }
    isPreparingNotifications = true
    defer { isPreparingNotifications = false }
    await notifications.prepare()
    await refresh()
  }

  func refresh() async {
    guard let client, !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    do {
      let received = try await client.companionNotices()
      try Task.checkCancellation()
      let instant = now()
      let messages = received.messages.filter { message in
        let expiry = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(message.expiresAt))
          ?? (try? Date.ISO8601FormatStyle().parse(message.expiresAt))
        expiries[message.id] = expiry ?? .distantPast
        return (expiry ?? .distantPast) > instant
      }
      let response = CompanionNoticesQueryResponseV1(
        schemaVersion: received.schemaVersion, messages: messages,
        messagesTruncated: received.messagesTruncated, pendingChanges: received.pendingChanges
      )
      let ids = Set(response.messages.map(\.id))
      presentedIDs.formIntersection(ids)
      postedIDs.formIntersection(ids)
      displayedIDs.formIntersection(ids)
      acknowledgedIDs.formIntersection(ids)
      acknowledgementFailures.formIntersection(ids)
      displayedIDs.formUnion(response.messages.filter(\.displayed).map(\.id))
      packet = response
      // A partial list cannot establish that an omitted message was withdrawn.
      let acknowledged = acknowledgedIDs.union(response.messages.filter(\.acknowledged).map(\.id))
      if response.messagesTruncated {
        await withdrawExpired()
        await notifications.withdraw(Set(acknowledged.map(Self.bannerID)))
      } else {
        expiries = expiries.filter { ids.contains($0.key) }
        await notifications.retainDelivered(
          prefix: "administrator-message.", keeping: Set(ids.subtracting(acknowledged).map(Self.bannerID))
        )
      }
      // A slow receipt must not delay the other banners in this response.
      for message in response.messages
      where !message.acknowledged && !acknowledgedIDs.contains(message.id)
        && !displayedIDs.contains(message.id) && !postedIDs.contains(message.id) {
        try Task.checkCancellation()
        if await notifications.post(Self.notification(message)) {
          if acknowledgedIDs.contains(message.id) {
            await notifications.withdraw([Self.bannerID(message.id)])
            continue
          }
          postedIDs.insert(message.id)
          presentedIDs.insert(message.id)
        }
      }
      for message in response.messages where presentedIDs.contains(message.id) {
        try Task.checkCancellation()
        await reportDisplayed(message.id)
      }
    } catch {
      // Do not present old messages or pending-change deadlines as current.
      if !Task.isCancelled {
        packet = nil
        await withdrawExpired()
      }
    }
  }

  private func withdrawExpired() async {
    let instant = now()
    let expired = expiries.filter { $0.value <= instant }.keys
    for id in expired { expiries.removeValue(forKey: id) }
    await notifications.withdraw(Set(expired.map(Self.bannerID)))
  }

  /// The headline in the scroll viewport is display evidence even when macOS denies banners.
  func messageAppeared(_ id: String) async {
    guard packet?.messages.contains(where: { $0.id == id }) == true else { return }
    presentedIDs.insert(id)
    await reportDisplayed(id)
  }

  func acknowledge(_ id: String) async {
    guard let client, let message = packet?.messages.first(where: { $0.id == id }),
      !message.acknowledged, !acknowledgedIDs.contains(id),
      acknowledgementInFlight.insert(id).inserted
    else { return }
    defer { acknowledgementInFlight.remove(id) }
    acknowledgementFailures.remove(id)
    do {
      try await client.reportCompanionNotice(id, event: .acknowledged)
      acknowledgedIDs.insert(id)
      displayedIDs.insert(id)
      postResultAnnouncement("\(Self.acknowledgedText).")
      await notifications.withdraw([Self.bannerID(id)])
    } catch {
      acknowledgementFailures.insert(id)
      postResultAnnouncement(Self.acknowledgementFailureText)
    }
  }

  private func reportDisplayed(_ id: String) async {
    guard let client, !displayedIDs.contains(id), displayReportsInFlight.insert(id).inserted else {
      return
    }
    defer { displayReportsInFlight.remove(id) }
    do {
      try await client.reportCompanionNotice(id, event: .displayed)
      displayedIDs.insert(id)
    } catch {
      // The next poll retries the idempotent receipt without posting another banner.
    }
  }

  nonisolated private static func bannerID(_ id: String) -> String { "administrator-message.\(id)" }

  private static func notification(_ message: CompanionNoticesMessageV1)
    -> BrewMDMCompanionNotification
  {
    let body = [message.body, message.deadlineText].compactMap { $0 }.joined(separator: "\n")
    return .init(
      category: .administratorMessages, title: message.title, body: body,
      identifier: bannerID(message.id))
  }
}
