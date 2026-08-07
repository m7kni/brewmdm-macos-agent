import BrewMDMXPC
import Foundation
import UserNotifications

struct BrewMDMCompanionNotification: Equatable, Sendable {
    let title: String
    let body: String
}

protocol BrewMDMNotificationDelivering: Sendable {
    func prepare() async
    func deliver(_ notification: BrewMDMCompanionNotification) async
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
}

actor BrewMDMUserNotificationDelivery: BrewMDMNotificationDelivering {
    private let center: any BrewMDMNotificationCenterProviding

    init(center: any BrewMDMNotificationCenterProviding = BrewMDMSystemNotificationCenter()) {
        self.center = center
    }

    func prepare() async {
        guard await center.authorization() == .notDetermined else { return }
        _ = try? await center.requestAuthorization()
    }

    func deliver(_ notification: BrewMDMCompanionNotification) async {
        switch await center.authorization() {
        case .denied:
            return
        case .notDetermined:
            guard (try? await center.requestAuthorization()) == true else { return }
        case .authorized:
            break
        }
        try? await center.deliver(notification)
    }
}

private final class BrewMDMSystemNotificationCenter: BrewMDMNotificationCenterProviding,
    @unchecked Sendable
{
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
                title: "Enrollment approved",
                body: "This Mac is now enrolled with BrewMDM."
            ))
        }
        if previous.compliance != current.compliance,
           previous.compliance != .notEvaluated,
           current.compliance != .notEvaluated
        {
            notifications.append(BrewMDMCompanionNotification(
                title: "Compliance changed",
                body: current.compliance == .compliant
                    ? "This Mac is compliant again."
                    : "This Mac now needs attention."
            ))
        }
        return notifications
    }
}
