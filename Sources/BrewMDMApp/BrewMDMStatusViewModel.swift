import BrewMDMXPC
import BrewMDMProtocol
import Foundation

enum BrewMDMAppStatus: Equatable, Sendable {
    case starting
    case awaitingApproval(BrewMDMEnrollmentPresentation)
    case enrolled
    case failedClosed
    case unavailable

    init(snapshot: BrewMDMDaemonStatusSnapshot) {
        switch snapshot.state {
        case .starting:
            self = .starting
        case .enrolled:
            self = .enrolled
        case .failedClosed:
            self = .failedClosed
        case .awaitingApproval:
            guard let locatorCode = snapshot.locatorCode,
                  let verificationURI = snapshot.verificationURI,
                  let expiresAt = snapshot.expiresAt
            else {
                self = .unavailable
                return
            }
            self = .awaitingApproval(BrewMDMEnrollmentPresentation(
                locatorCode: locatorCode,
                verificationURI: verificationURI,
                expiresAt: expiresAt,
                locatorRotated: snapshot.locatorRotated
            ))
        }
    }
}

struct BrewMDMEnrollmentPresentation: Equatable, Sendable {
    let locatorCode: String
    let verificationURI: String
    let expiresAt: UInt64
    let locatorRotated: Bool

    var verificationURL: URL? { URL(string: verificationURI) }
}

@MainActor
final class BrewMDMStatusViewModel: ObservableObject {
    @Published private(set) var status: BrewMDMAppStatus = .unavailable
    @Published private(set) var snapshot: BrewMDMDaemonStatusSnapshot?
    @Published private(set) var isRefreshing = false

    private let client: any BrewMDMDaemonStatusRequesting
    private let notifications: any BrewMDMNotificationDelivering
    private let sleep: @Sendable (UInt64) async throws -> Void
    private var refreshGeneration = 0
    private var lastObservedSnapshot: BrewMDMDaemonStatusSnapshot?

    static let statusRefreshIntervalSeconds = UInt64(
        CompanionAppRuntimeLimitsV1.statusRefreshIntervalSeconds
    )

    init(
        client: any BrewMDMDaemonStatusRequesting,
        notifications: any BrewMDMNotificationDelivering = BrewMDMNoopNotificationDelivery(),
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(Int64(seconds)))
        }
    ) {
        self.client = client
        self.notifications = notifications
        self.sleep = sleep
    }

    var isDaemonReachable: Bool { snapshot != nil }

    var menuBarSystemImage: String {
        switch status {
        case .enrolled where snapshot?.compliance == .nonCompliant:
            "checkmark.shield.trianglebadge.exclamationmark"
        case .enrolled:
            "checkmark.shield"
        case .awaitingApproval:
            "person.badge.clock"
        case .starting:
            "hourglass"
        case .failedClosed, .unavailable:
            "exclamationmark.shield"
        }
    }

    var statusLabel: String {
        switch status {
        case .starting:
            "Starting"
        case .awaitingApproval:
            "Approval needed"
        case .enrolled:
            "Enrolled"
        case .failedClosed:
            "Blocked"
        case .unavailable:
            "Daemon unavailable"
        }
    }

    func prepareNotifications() async {
        await notifications.prepare()
    }

    func run() async {
        await prepareNotifications()
        while !Task.isCancelled {
            await refresh()
            do {
                try await sleep(Self.statusRefreshIntervalSeconds)
            } catch {
                return
            }
        }
    }

    func refresh() async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isRefreshing = true
        do {
            let refreshedSnapshot = try await client.status()
            guard generation == refreshGeneration else { return }
            let previousSnapshot = lastObservedSnapshot
            lastObservedSnapshot = refreshedSnapshot
            snapshot = refreshedSnapshot
            status = BrewMDMAppStatus(snapshot: refreshedSnapshot)
            for notification in BrewMDMNotificationTransition.notifications(
                previous: previousSnapshot,
                current: refreshedSnapshot
            ) {
                await notifications.deliver(notification)
            }
        } catch {
            guard generation == refreshGeneration else { return }
            snapshot = nil
            status = .unavailable
        }
        guard generation == refreshGeneration else { return }
        isRefreshing = false
    }
}

struct BrewMDMUnavailableStatusClient: BrewMDMDaemonStatusRequesting {
    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        throw BrewMDMDaemonStatusClientError.connectionUnavailable
    }
}
