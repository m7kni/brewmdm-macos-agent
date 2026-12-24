import BrewMDMXPC
import Foundation
import UserNotifications

enum BrewMDMNotificationUrgency: String, Equatable, Sendable {
    case standard
    case timeSensitive = "time-sensitive"
}

struct BrewMDMCompanionNotification: Equatable, Sendable {
    let category: BrewMDMNotificationCategory
    let title: String
    let body: String
    let urgency: BrewMDMNotificationUrgency
    let identifier: String?

    init(
        category: BrewMDMNotificationCategory = .status,
        title: String,
        body: String,
        urgency: BrewMDMNotificationUrgency = .standard,
        identifier: String? = nil
    ) {
        self.category = category
        self.title = title
        self.body = body
        self.urgency = urgency
        self.identifier = identifier
    }
}

enum BrewMDMNotificationCategory: String, CaseIterable, Sendable {
    case status
    case operations
    case requests
    case updates
    case administratorMessages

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
    func withdraw(_ identifiers: Set<String>) async
    func retainDelivered(prefix: String, keeping: Set<String>) async
    func deliver(_ notification: BrewMDMCompanionNotification) async
    func post(_ notification: BrewMDMCompanionNotification) async -> Bool
}

extension BrewMDMNotificationDelivering {
    func withdraw(_: Set<String>) async {}
    func retainDelivered(prefix _: String, keeping _: Set<String>) async {}

    func post(_: BrewMDMCompanionNotification) async -> Bool { false }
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
    func deliveredIdentifiers() async -> Set<String>
    func withdraw(_ identifiers: Set<String>) async
    func authorization() async -> BrewMDMNotificationAuthorization
    func requestAuthorization() async throws -> Bool
    func deliver(_ notification: BrewMDMCompanionNotification) async throws
}

extension BrewMDMNotificationCenterProviding {
    func deliveredIdentifiers() async -> Set<String> { [] }
    func withdraw(_: Set<String>) async {}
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

    func withdraw(_ identifiers: Set<String>) async {
        if !identifiers.isEmpty { await center.withdraw(identifiers) }
    }

    func retainDelivered(prefix: String, keeping: Set<String>) async {
        let delivered = await center.deliveredIdentifiers()
        await withdraw(delivered.filter { $0.hasPrefix(prefix) && !keeping.contains($0) })
    }

    func prepare() async {
        guard await center.authorization() == .notDetermined else { return }
        _ = try? await center.requestAuthorization()
    }

    func deliver(_ notification: BrewMDMCompanionNotification) async {
        _ = await post(notification)
    }

    /// Success means Notification Centre accepted the request, not that the user read it.
    func post(_ notification: BrewMDMCompanionNotification) async -> Bool {
        guard preferences.isEnabled(notification.category), await center.authorization() == .authorized else {
            return false
        }
        do {
            try await center.deliver(notification)
            return true
        } catch {
            return false
        }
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

    func deliveredIdentifiers() async -> Set<String> {
        await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { delivered in
                continuation.resume(returning: Set(delivered.map { $0.request.identifier }))
            }
        }
    }

    func withdraw(_ identifiers: Set<String>) async {
        center.removeDeliveredNotifications(withIdentifiers: Array(identifiers))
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
        content.interruptionLevel = notification.urgency == .timeSensitive
            ? .timeSensitive
            : .active
        try await center.add(UNNotificationRequest(
            identifier: notification.identifier ?? UUID().uuidString,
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
                category: .status,
                title: "Enrollment approved",
                body: "This Mac is now enrolled with BrewMDM.",
                identifier: "device-state.enrolled"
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
                    : "This Mac now needs attention.",
                identifier: "device-state.\(current.compliance.rawValue)"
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
            let outcome = BrewMDMNativePresentation.operationState(operation).title
            let succeeded = operation.state == .succeeded
            notifications.append(BrewMDMCompanionNotification(
                category: .operations,
                title: "\(action) \(succeeded ? "completed" : outcome.lowercased())",
                body: succeeded
                    ? "\(operation.targetIdentity): \(outcome)."
                    : "Check Activity in BrewMDM for details. \(operation.targetIdentity)"
            ))
        }
        return notifications
    }
}
