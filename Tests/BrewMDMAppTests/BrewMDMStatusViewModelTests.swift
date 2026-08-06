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
