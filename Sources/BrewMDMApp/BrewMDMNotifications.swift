import BrewMDMXPC
import Foundation
import UserNotifications

struct BrewMDMCompanionNotification: Equatable, Sendable {
    let category: BrewMDMNotificationCategory
    let title: String
    let body: String

    init(
        category: BrewMDMNotificationCategory = .status,
        title: String,
        body: String
    ) {
        self.category = category
        self.title = title
        self.body = body
    }
}

enum BrewMDMNotificationCategory: String, CaseIterable, Sendable {
    case status
    case operations
    case requests
    case updates

    var preferenceKey: String { "notifications.\(rawValue).enabled" }
}

final class BrewMDMNotificationPreferences: @unchecked Sendable {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func isEnabled(_ category: BrewMDMNotificationCategory) -> Bool {
        defaults.object(forKey: category.preferenceKey) == nil
            || defaults.bool(forKey: category.preferenceKey)
    }
}

protocol BrewMDMNotificationDelivering: Sendable {
    func prepare() async
    func deliver(_ notification: BrewMDMCompanionNotification) async
    func deliverNotice(_ message: BrewMDMNoticeSnapshot.Message) async -> Bool
    func removeNotices(_ handles: [UUID]) async
    func clearNoticeAlerts() async
}

extension BrewMDMNotificationDelivering {
    func deliverNotice(_: BrewMDMNoticeSnapshot.Message) async -> Bool { false }
    func removeNotices(_: [UUID]) async {}
    func clearNoticeAlerts() async {}
}

struct BrewMDMNoopNotificationDelivery: BrewMDMNotificationDelivering {
    func prepare() async {}
    func deliver(_: BrewMDMCompanionNotification) async {}
}

enum BrewMDMNotificationAuthorization: Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
}

protocol BrewMDMNotificationCenterProviding: Sendable {
    func authorization() async -> BrewMDMNotificationAuthorization
    func requestAuthorization() async throws -> Bool
    func deliver(_ notification: BrewMDMCompanionNotification) async throws
    func deliverNotice(_ message: BrewMDMNoticeSnapshot.Message) async throws
    func removeNotices(_ handles: [UUID]) async
    func clearNoticeAlerts() async
}

extension BrewMDMNotificationCenterProviding {
    func deliverNotice(_: BrewMDMNoticeSnapshot.Message) async throws { throw CancellationError() }
    func removeNotices(_: [UUID]) async {}
    func clearNoticeAlerts() async {}
}

actor BrewMDMUserNotificationDelivery: BrewMDMNotificationDelivering {
    private let center: any BrewMDMNotificationCenterProviding
    private let preferences: BrewMDMNotificationPreferences

    init(
        center: any BrewMDMNotificationCenterProviding = BrewMDMSystemNotificationCenter(),
        preferences: BrewMDMNotificationPreferences = BrewMDMNotificationPreferences()
    ) {
        self.center = center
        self.preferences = preferences
    }

    func prepare() async {
        guard await center.authorization() == .notDetermined else { return }
        _ = try? await center.requestAuthorization()
    }

    func deliver(_ notification: BrewMDMCompanionNotification) async {
        if !preferences.isEnabled(notification.category) {
            return
        }
        switch await center.authorization() {
        case .denied:
            return
        case .notDetermined:
            return
        case .authorized:
            break
        }
        try? await center.deliver(notification)
    }

    func deliverNotice(_ message: BrewMDMNoticeSnapshot.Message) async -> Bool {
        guard preferences.isEnabled(.status), await center.authorization() == .authorized,
              message.expiresAt > Date() else { return false }
        do {
            try await center.deliverNotice(message)
            if message.expiresAt <= Date() { await center.removeNotices([message.id]) }
            return true
        } catch {
            return false
        }
    }

    func removeNotices(_ handles: [UUID]) async { await center.removeNotices(handles) }

    func clearNoticeAlerts() async { await center.clearNoticeAlerts() }
}

private final class BrewMDMSystemNotificationCenter: BrewMDMNotificationCenterProviding,
    @unchecked Sendable
{
    private static let noticePrefix = "brewmdm.notice."
    private let center: UNUserNotificationCenter
    private let notificationDelegate: BrewMDMNotificationDelegate

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
        notificationDelegate = BrewMDMNotificationDelegate()
        center.delegate = notificationDelegate
    }

    func authorization() async -> BrewMDMNotificationAuthorization {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        case .authorized, .provisional, .ephemeral:
            return .authorized
        @unknown default:
            return .denied
        }
    }

    func requestAuthorization() async throws -> Bool {
        try await center.requestAuthorization(options: [.alert, .sound])
    }

    func deliver(_ notification: BrewMDMCompanionNotification) async throws {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default
        try await center.add(UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        ))
    }

    func deliverNotice(_ message: BrewMDMNoticeSnapshot.Message) async throws {
        let content = UNMutableNotificationContent()
        content.title = message.title
        content.body = message.body
        if let deadline = message.deadlineText { content.subtitle = deadline }
        content.sound = .default
        try await center.add(UNNotificationRequest(
            identifier: Self.noticePrefix + message.id.uuidString, content: content, trigger: nil
        ))
    }

    func removeNotices(_ handles: [UUID]) async {
        removeNoticeIdentifiers(handles.map { Self.noticePrefix + $0.uuidString })
    }

    func clearNoticeAlerts() async {
        let pending: [String] = await withCheckedContinuation { continuation in
            center.getPendingNotificationRequests { requests in
                continuation.resume(returning: requests.map(\.identifier))
            }
        }
        let delivered: [String] = await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { notifications in
                continuation.resume(returning: notifications.map(\.request.identifier))
            }
        }
        removeNoticeIdentifiers((pending + delivered).filter { $0.hasPrefix(Self.noticePrefix) })
    }

    private func removeNoticeIdentifiers(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

private final class BrewMDMNotificationDelegate: NSObject,
    UNUserNotificationCenterDelegate, @unchecked Sendable
{
    func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

enum BrewMDMNotificationTransition {
    static func notifications(
        previous: BrewMDMDaemonStatusSnapshot?,
        current: BrewMDMDaemonStatusSnapshot
    ) -> [BrewMDMCompanionNotification] {
        guard let previous else { return [] }
        var notifications: [BrewMDMCompanionNotification] = []
        if previous.state == .awaitingApproval, current.state == .enrolled {
            notifications.append(BrewMDMCompanionNotification(
                category: .status,
                title: "Enrollment approved",
                body: "This Mac is now enrolled with BrewMDM."
            ))
        }
        if previous.compliance != current.compliance,
           previous.compliance != .notEvaluated,
           current.compliance != .notEvaluated
        {
            notifications.append(BrewMDMCompanionNotification(
                category: .status,
                title: "Compliance changed",
                body: current.compliance == .compliant
                    ? "This Mac is compliant again."
                    : "This Mac now needs attention."
            ))
        }
        if let operation = current.recentOperation,
           previous.recentOperation?.presentationID != operation.presentationID
             || previous.recentOperation?.state != operation.state
        {
            let action = switch operation.operation {
            case .install: "Install"
            case .upgrade: "Upgrade"
            case .uninstall: "Removal"
            case .tapAdd: "Tap addition"
            }
            notifications.append(BrewMDMCompanionNotification(
                category: .operations,
                title: "\(action) \(operation.state == .succeeded ? "completed" : "finished")",
                body: "\(operation.targetIdentity): \(BrewMDMNativePresentation.operationState(operation).title)."
            ))
        }
        return notifications
    }
}
