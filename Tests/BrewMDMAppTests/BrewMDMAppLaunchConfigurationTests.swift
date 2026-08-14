import BrewMDMXPC
import Testing

@testable import BrewMDMApp

@Suite("BrewMDM app launch configuration")
struct BrewMDMAppLaunchConfigurationTests {
    @Test("pins the status client to the daemon after validating the app identity")
    func makesConfiguration() throws {
        let configuration = try BrewMDMAppLaunchConfiguration.make(
            signingInfo: SigningInfoFixture(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: BrewMDMExecutableContract.appBundleIdentifier
            )
        )

        #expect(configuration.machServiceName.rawValue == BrewMDMDaemonStatusContract.machServiceName)
        #expect(configuration.daemonIdentity.bundleIdentifier == BrewMDMExecutableContract.daemonBundleIdentifier)
    }

    @Test("refuses an unexpected app bundle identity")
    func rejectsUnexpectedAppIdentity() {
        #expect(throws: BrewMDMAppLaunchError.unexpectedSelfIdentifier) {
            try BrewMDMAppLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(
                    teamIdentifier: "ABCDE12345",
                bundleIdentifier: BrewMDMExecutableContract.appBundleIdentifier + ".unexpected"
                )
            )
        }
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
