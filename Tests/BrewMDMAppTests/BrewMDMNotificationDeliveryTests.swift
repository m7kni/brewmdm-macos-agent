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
