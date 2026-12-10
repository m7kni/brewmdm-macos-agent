import BrewMDMXPC
import Foundation
import SwiftUI

@MainActor
final class BrewMDMNoticesModel: ObservableObject {
  @Published private(set) var snapshot: BrewMDMNoticeSnapshot?
  @Published private(set) var busy = false
  @Published private(set) var receiptFailed = false

  private let client: (any BrewMDMNoticeRequesting)?
  private let notifications: any BrewMDMNotificationDelivering
  private let now: @Sendable () -> Date
  private var visible: Set<UUID> = []
  private var alerted: [UUID: Date] = [:]
  private var activeAlerts: Set<UUID> = []
  private var expiryTask: Task<Void, Never>?

  init(
    client: (any BrewMDMNoticeRequesting)?, notifications: any BrewMDMNotificationDelivering,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.client = client
    self.notifications = notifications
    self.now = now
  }

  func run() async {
    guard client != nil else { return }
    await notifications.clearNoticeAlerts()
    while !Task.isCancelled {
      await refresh()
      do { try await Task.sleep(for: .seconds(30)) } catch { break }
    }
    await discard()
  }

  func refresh() async {
    guard !busy, let client else { return }
    busy = true
    defer { busy = false }
    do {
      var result = try await client.notices()
      try Task.checkCancellation()
      result.messages.removeAll { $0.expiresAt <= now() }
      snapshot = result
      let current = Set(result.messages.map(\.id))
      visible.formIntersection(current)
      alerted = alerted.filter { current.contains($0.key) }
      receiptFailed = false
      armExpiry()
      await reconcileAlerts()
      for message in result.messages where !message.displayed && alerted[message.id] == nil {
        guard !Task.isCancelled else { break }
        guard message.expiresAt > now() else { continue }
        if await notifications.deliverNotice(message) {
          alerted[message.id] = message.expiresAt
          activeAlerts.insert(message.id)
        }
      }
      await reconcileAlerts()
      await reportVisible()
    } catch {
      // An unsupported or refused query is not a fresh empty result.
      await discard()
    }
  }

  func setVisibility(_ id: UUID, isVisible: Bool) {
    if isVisible { visible.insert(id) } else { visible.remove(id) }
  }

  func flushVisibleReceipts() async {
    guard !busy, !receiptFailed else { return }
    busy = true
    defer { busy = false }
    await reportVisible()
  }

  func acknowledge(_ id: UUID) async {
    guard !busy, let message = snapshot?.messages.first(where: { $0.id == id }),
          message.expiresAt > now(), !message.acknowledged else { return }
    busy = true
    defer { busy = false }
    await report(id, acknowledge: true)
    await reportVisible()
  }

  private func reportVisible() async {
    for id in snapshot?.messages.map(\.id) ?? [] {
      guard !receiptFailed, !Task.isCancelled else { return }
      guard visible.contains(id), let message = snapshot?.messages.first(where: { $0.id == id }),
            !message.displayed, message.expiresAt > now() else { continue }
      await report(id, acknowledge: false)
    }
  }

  private func report(_ id: UUID, acknowledge: Bool) async {
    do {
      guard let receipt = try await client?.noticeReceipt(id, acknowledge: acknowledge),
            receipt.handle == id, !acknowledge || receipt.acknowledged else {
        receiptFailed = true
        await discard()
        return
      }
      guard let message = snapshot?.messages.first(where: { $0.id == id }), message.expiresAt > now(),
            let index = snapshot?.messages.firstIndex(where: { $0.id == id }) else { return }
      snapshot?.messages[index].displayed = true
      if receipt.acknowledged { snapshot?.messages[index].acknowledged = true }
      receiptFailed = false
      await reconcileAlerts()
    } catch {
      receiptFailed = true
      await discard()
    }
  }

  private func armExpiry() {
    expiryTask?.cancel()
    guard let expiry = snapshot?.messages.map(\.expiresAt).min() else { return }
    expiryTask = Task { [weak self, now] in
      do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSince(now())))) } catch { return }
      guard let self else { return }
      self.snapshot?.messages.removeAll { $0.expiresAt <= now() }
      self.armExpiry()
      await self.reconcileAlerts()
    }
  }

  private func reconcileAlerts() async {
    let instant = now()
    let current = Set((snapshot?.messages ?? []).filter { !$0.acknowledged && $0.expiresAt > instant }.map(\.id))
    let removed = activeAlerts.subtracting(current)
    activeAlerts.subtract(removed)
    alerted = alerted.filter { $0.value > instant }
    if !removed.isEmpty { await notifications.removeNotices(Array(removed)) }
  }

  private func discard() async {
    snapshot = nil
    visible.removeAll()
    expiryTask?.cancel()
    expiryTask = nil
    await reconcileAlerts()
  }
}
