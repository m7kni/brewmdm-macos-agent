import Foundation
import BrewMDMXPC
import Testing

@testable import BrewMDMApp

@Suite("BrewMDM companion notifications")
struct BrewMDMNotificationDeliveryTests {
    @Test("denied authorization silently suppresses delivery")
    func deniedAuthorizationIsSilent() async {
        let center = NotificationCenterFixture(status: .denied)
        let delivery = BrewMDMUserNotificationDelivery(center: center)

        await delivery.prepare()
        await delivery.deliver(BrewMDMCompanionNotification(
            title: "Compliance changed",
            body: "This Mac now needs attention."
        ))

        #expect(await center.authorizationRequests == 0)
        #expect(await center.deliveries.isEmpty)
    }

    @Test("undecided authorization suppresses delivery without prompting")
    func undecidedAuthorizationSuppressesDelivery() async {
        let center = NotificationCenterFixture(status: .notDetermined, grantsRequest: true)
        let delivery = BrewMDMUserNotificationDelivery(center: center)
        let notification = BrewMDMCompanionNotification(
            title: "Enrollment approved",
            body: "This Mac is now enrolled with BrewMDM."
        )

        await delivery.deliver(notification)

        #expect(await center.authorizationRequests == 0)
        #expect(await center.deliveries.isEmpty)
    }

    @Test("explicit preparation requests once and then delivers when granted")
    func explicitlyPreparesThenDeliversWhenGranted() async {
        let center = NotificationCenterFixture(status: .notDetermined, grantsRequest: true)
        let delivery = BrewMDMUserNotificationDelivery(center: center)
        let notification = BrewMDMCompanionNotification(
            title: "Enrollment approved",
            body: "This Mac is now enrolled with BrewMDM."
        )

        await delivery.prepare()
        await delivery.deliver(notification)

        #expect(await center.authorizationRequests == 1)
        #expect(await center.deliveries == [notification])
    }

    @Test("each user-facing notification category can be disabled independently")
    func categoryOptOutIsIndependent() async {
        let notifications = [
            BrewMDMCompanionNotification(
                category: .operations,
                title: "Install completed",
                body: "homebrew/core/tree: Succeeded."
            ),
            BrewMDMCompanionNotification(
                category: .requests,
                title: "Software request approved",
                body: "homebrew/core/tree was approved."
            ),
            BrewMDMCompanionNotification(
                category: .updates,
                title: "BrewMDM updated",
                body: "The agent was updated."
            ),
        ]
        for disabledCategory in [
            BrewMDMNotificationCategory.operations, .requests, .updates,
        ] {
            let defaults = UserDefaults(
                suiteName: "BrewMDMNotificationDeliveryTests.\(UUID().uuidString)"
            )!
            defaults.set(false, forKey: disabledCategory.preferenceKey)
            let center = NotificationCenterFixture(status: .authorized)
            let delivery = BrewMDMUserNotificationDelivery(
                center: center,
                preferences: BrewMDMNotificationPreferences(defaults: defaults)
            )
            for notification in notifications {
                await delivery.deliver(notification)
            }
            #expect(await center.deliveries == notifications.filter {
                $0.category != disabledCategory
            })
        }
    }

    @Test("new terminal operations notify once with package and disposition")
    func operationCompletionTransition() throws {
        let operation = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(),
            operation: .uninstall,
            targetKind: .formula,
            targetIdentity: "homebrew/core/example",
            state: .succeeded,
            finishedAt: 1_785_751_800
        )
        let previous = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: nil,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: nil
        )
        let current = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: nil,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: operation,
            operationHistory: [operation]
        )

        #expect(BrewMDMNotificationTransition.notifications(previous: previous, current: current) == [
            .init(
                category: .operations,
                title: "Removal completed",
                body: "homebrew/core/example: Succeeded."
            ),
        ])
        #expect(BrewMDMNotificationTransition.notifications(previous: current, current: current).isEmpty)
    }
}

private actor NotificationCenterFixture: BrewMDMNotificationCenterProviding {
    private var status: BrewMDMNotificationAuthorization
    private let grantsRequest: Bool
    private(set) var authorizationRequests = 0
    private(set) var deliveries: [BrewMDMCompanionNotification] = []

    init(
        status: BrewMDMNotificationAuthorization,
        grantsRequest: Bool = false
    ) {
        self.status = status
        self.grantsRequest = grantsRequest
    }

    func authorization() async -> BrewMDMNotificationAuthorization {
        status
    }

    func requestAuthorization() async throws -> Bool {
        authorizationRequests += 1
        status = grantsRequest ? .authorized : .denied
        return grantsRequest
    }

    func deliver(_ notification: BrewMDMCompanionNotification) async throws {
        deliveries.append(notification)
    }
}
