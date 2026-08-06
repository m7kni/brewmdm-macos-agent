import BrewMDMXPC
import Testing

@testable import BrewMDMApp

@Suite("BrewMDM native status companion")
struct BrewMDMStatusViewModelTests {
    @Test("renders every closed daemon status from a status fixture")
    @MainActor
    func rendersClosedStatuses() async {
        for (snapshot, expected) in [
            (BrewMDMDaemonStatusSnapshot(state: .starting), BrewMDMAppStatus.starting),
            (BrewMDMDaemonStatusSnapshot(state: .enrolled), .enrolled),
            (BrewMDMDaemonStatusSnapshot(state: .failedClosed), .failedClosed),
        ] {
            let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))
            await model.refresh()
            #expect(model.status == expected)
        }
    }

    @Test("presents the bounded awaiting approval fixture")
    @MainActor
    func rendersAwaitingApproval() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: true
        )
        let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))

        await model.refresh()

        #expect(model.status == .awaitingApproval(BrewMDMEnrollmentPresentation(
            locatorCode: "01HJKMNP",
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: true
        )))
    }

    @Test("presents unavailable when the bounded status request fails")
    @MainActor
    func rendersUnavailable() async {
        let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: nil))

        await model.refresh()

        #expect(model.status == .unavailable)
    }

    @Test("keeps the latest refresh active and ignores an older completion")
    @MainActor
    func fencesOverlappingRefreshes() async {
        let gate = RefreshGate()
        let model = BrewMDMStatusViewModel(client: GatedStatusClient(gate: gate))

        let first = Task { await model.refresh() }
        await gate.waitForRequestCount(1)
        let second = Task { await model.refresh() }
        await gate.waitForRequestCount(2)

        await gate.resume(request: 0, with: BrewMDMDaemonStatusSnapshot(state: .starting))
        await first.value

        #expect(model.isRefreshing)
        #expect(model.status == .unavailable)

        await gate.resume(request: 1, with: BrewMDMDaemonStatusSnapshot(state: .enrolled))
        await second.value

        #expect(!model.isRefreshing)
        #expect(model.status == .enrolled)
    }

    @Test("does not let a stale refresh overwrite the newest status")
    @MainActor
    func ignoresStaleRefreshResult() async {
        let gate = RefreshGate()
        let model = BrewMDMStatusViewModel(client: GatedStatusClient(gate: gate))

        let first = Task { await model.refresh() }
        await gate.waitForRequestCount(1)
        let second = Task { await model.refresh() }
        await gate.waitForRequestCount(2)

        await gate.resume(request: 1, with: BrewMDMDaemonStatusSnapshot(state: .enrolled))
        await second.value
        await gate.resume(request: 0, with: BrewMDMDaemonStatusSnapshot(state: .failedClosed))
        await first.value

        #expect(!model.isRefreshing)
        #expect(model.status == .enrolled)
    }

    @Test("pins the status client to the daemon identity after validating the app identity")
    func makesLaunchConfiguration() throws {
        let configuration = try BrewMDMAppLaunchConfiguration.make(
            signingInfo: SigningInfoFixture(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: "uk.brewmdm.app"
            )
        )

        #expect(configuration.machServiceName.rawValue == "uk.brewmdm.daemon.status")
        #expect(configuration.daemonIdentity.bundleIdentifier == "uk.brewmdm.daemon")
    }

    @Test("refuses an app bundle identity other than the signed companion")
    func rejectsUnexpectedAppIdentity() {
        #expect(throws: BrewMDMAppLaunchError.unexpectedSelfIdentifier) {
            try BrewMDMAppLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(
                    teamIdentifier: "ABCDE12345",
                    bundleIdentifier: "uk.brewmdm.not-the-app"
                )
            )
        }
    }
}

private struct StatusClientFixture: BrewMDMDaemonStatusRequesting {
    let snapshot: BrewMDMDaemonStatusSnapshot?

    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        guard let snapshot else {
            throw BrewMDMDaemonStatusClientError.connectionUnavailable
        }
        return snapshot
    }
}

private struct GatedStatusClient: BrewMDMDaemonStatusRequesting {
    let gate: RefreshGate

    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        await gate.request()
    }
}

private actor RefreshGate {
    private var nextRequest = 0
    private var pending: [Int: CheckedContinuation<BrewMDMDaemonStatusSnapshot, Never>] = [:]
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []

    func request() async -> BrewMDMDaemonStatusSnapshot {
        let request = nextRequest
        nextRequest += 1
        return await withCheckedContinuation { continuation in
            pending[request] = continuation
            let waiters = requestWaiters
            requestWaiters = []
            waiters.forEach { $0.resume() }
        }
    }

    func waitForRequestCount(_ count: Int) async {
        guard nextRequest < count else { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }

    func resume(request: Int, with snapshot: BrewMDMDaemonStatusSnapshot) {
        pending.removeValue(forKey: request)?.resume(returning: snapshot)
    }
}

private struct SigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    let teamIdentifier: String
    let bundleIdentifier: String

    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo {
        BrewMDMSelfSigningInfo(
            teamIdentifier: teamIdentifier,
            bundleIdentifier: bundleIdentifier
        )
    }
}
