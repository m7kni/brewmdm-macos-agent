import BrewMDMBuild
import Testing
@testable import BrewMDMCLI
@testable import BrewMDMXPC

@Suite("user CLI shim")
struct BrewMDMCLITests {
    @Test("CLI launch derives only the fixed daemon-status identity from its own Team ID")
    func launchConfigurationIsFixed() throws {
        let configuration = try BrewMDMCLILaunchConfiguration.make(
            signingInfo: CLISigningInfoFixture(.init(teamIdentifier: "ABCDE12345", bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier))
        )

        #expect(configuration.machServiceName.rawValue == BrewMDMDaemonStatusContract.machServiceName)
        #expect(configuration.daemonIdentity.bundleIdentifier == BrewMDMExecutableContract.daemonBundleIdentifier)
        #expect(throws: BrewMDMCLILaunchError.unexpectedSelfIdentifier) {
            try BrewMDMCLILaunchConfiguration.make(
                signingInfo: CLISigningInfoFixture(.init(teamIdentifier: "ABCDE12345", bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier + ".unexpected"))
            )
        }
        #expect(throws: CLISigningInfoFixtureError.failed) {
            try BrewMDMCLILaunchConfiguration.make(signingInfo: CLISigningInfoFixture(error: CLISigningInfoFixtureError.failed))
        }
    }

    @Test("CLI checks its fixed argv before attempting the signed daemon connection")
    func executableUsesFixedArguments() async {
        let unavailable = await BrewMDMCLIExecutable.run(
            arguments: ["status"],
            signingInfo: CLISigningInfoFixture(error: CLISigningInfoFixtureError.failed)
        )
        let invalid = await BrewMDMCLIExecutable.run(
            arguments: ["status", "unexpected"],
            signingInfo: CLISigningInfoFixture(error: CLISigningInfoFixtureError.failed)
        )

        #expect(unavailable.standardOutput == "unavailable\n")
        #expect(unavailable.exitStatus == 1)
        #expect(invalid.standardOutput == "invalid invocation\n")
        #expect(invalid.exitStatus == 1)
    }

    @Test("CLI executable presents the signed daemon status reply")
    func executablePresentsDaemonStatus() async {
        let result = await BrewMDMCLIExecutable.run(
            arguments: ["status"],
            signingInfo: CLISigningInfoFixture(.init(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier
            )),
            clientFactory: { _ in
                DaemonStatusClientFixture(BrewMDMDaemonStatusSnapshot(state: .enrolled))
            }
        )

        #expect(result.standardOutput == variantPrefix + "enrolled\n")
        #expect(result.exitStatus == 0)
    }
    @Test("only the implemented fixed support subcommands are accepted; path and argv tricks are rejected")
    func parsesFixedCommands() throws {
        #expect(try BrewMDMCLICommand.parse(arguments: ["status"]) == .status)
        #expect(try BrewMDMCLICommand.parse(arguments: ["doctor"]) == .doctor)
        #expect(throws: BrewMDMCLIError.invalidInvocation) {
            try BrewMDMCLICommand.parse(arguments: ["export-diagnostics"])
        }
        #expect(throws: BrewMDMCLIError.invalidInvocation) {
            try BrewMDMCLICommand.parse(arguments: ["run", "/bin/sh"])
        }
        #expect(throws: BrewMDMCLIError.invalidInvocation) {
            try BrewMDMCLICommand.parse(arguments: ["status", "/tmp/anything"])
        }
    }

    @Test("doctor reports every named check and exits non-zero on any failure")
    func doctorReportsClosedChecks() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: nil
        )
        let passing = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(snapshot),
            isExecutable: { _ in true }
        ).run()
        #expect(passing.exitStatus == 0)
        for name in [
            "daemon-running-and-enrolled", "policy-trust-state-present",
            "containment-executor-launchable", "path-shim-intact",
            "homebrew-reachable", "control-plane-reachable",
        ] {
            #expect(passing.standardOutput.contains("PASS \(name):"))
        }

        let intelHomebrew = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(snapshot),
            isExecutable: { $0 != "/opt/homebrew/bin/brew" }
        ).run()
        #expect(intelHomebrew.standardOutput.contains("PASS homebrew-reachable:"))

        let failing = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(error: DaemonStatusFixtureError.unavailable),
            isExecutable: { _ in false }
        ).run()
        #expect(failing.exitStatus == 1)
        #expect(failing.standardOutput.split(separator: "\n").allSatisfy { $0.hasPrefix("FAIL ") })
    }

    @Test("the CLI does not interpret a denied helper reply")
    func deniedReplyHasNoDetail() async {
        let client = CLIClientFixture(reply: .denied)
        let shim = BrewMDMCLI(client: client)

        let result = await shim.run(arguments: ["status"])

        #expect(result == .denied)
        #expect(client.callCount == 1)
    }

    @Test("enrollment status presents the current locator and warns that restart replaces it")
    func presentsCurrentEnrollmentLocator() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: false
        )
        let result = await BrewMDMEnrollmentStatusCLI(
            client: DaemonStatusClientFixture(snapshot)
        ).run()

        #expect(result.exitStatus == 0)
        #expect(result.standardOutput.hasPrefix(variantPrefix))
        #expect(result.standardOutput.contains("Current enrollment code: 01HJKMNP"))
        #expect(result.standardOutput.contains("https://brewmdm.uk/activate-device?code=01HJKMNP"))
        #expect(result.standardOutput.contains("A daemon restart replaces this code."))
        #expect(result.standardOutput.contains("Do not approve a code shown by an earlier status check."))
    }

    @Test("enrollment status explicitly invalidates the previous locator after rotation")
    func presentsLocatorRotation() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: true
        )
        let result = await BrewMDMEnrollmentStatusCLI(
            client: DaemonStatusClientFixture(snapshot)
        ).run()

        #expect(result.standardOutput.contains("Enrollment code rotated."))
        #expect(result.standardOutput.contains("The previous code is invalid."))
        #expect(result.standardOutput.contains("Current enrollment code: 01HJKMNP"))
    }

    @Test("enrollment status exposes only closed non-secret states")
    func presentsClosedStates() async {
        let states: [(BrewMDMDaemonStatusState, String, Int32)] = [
            (.starting, variantPrefix + "enrollment starting\n", 0),
            (.enrolled, variantPrefix + "enrolled\n", 0),
            (.failedClosed, variantPrefix + "enrollment blocked\n", 1),
        ]
        for (state, output, exitStatus) in states {
            let result = await BrewMDMEnrollmentStatusCLI(
                client: DaemonStatusClientFixture(BrewMDMDaemonStatusSnapshot(state: state))
            ).run()
            #expect(result.standardOutput == output)
            #expect(result.exitStatus == exitStatus)
        }

        let unavailable = await BrewMDMEnrollmentStatusCLI(
            client: DaemonStatusClientFixture(error: DaemonStatusFixtureError.unavailable)
        ).run()
        #expect(unavailable.standardOutput == variantPrefix + "unavailable\n")
        #expect(unavailable.exitStatus == 1)
    }
}

private let variantPrefix = "build variant: \(BrewMDMAgentBuild.variant.rawValue)\n"

private struct CLISigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    let result: Result<BrewMDMSelfSigningInfo, Error>

    init(_ value: BrewMDMSelfSigningInfo) {
        result = .success(value)
    }

    init(error: Error) {
        result = .failure(error)
    }

    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo {
        try result.get()
    }
}

private enum CLISigningInfoFixtureError: Error {
    case failed
}

private final class CLIClientFixture: BrewMDMRootHelperStatusRequesting, @unchecked Sendable {
    private let reply: BrewMDMRootHelperOutcome
    private(set) var callCount = 0

    init(reply: BrewMDMRootHelperOutcome) {
        self.reply = reply
    }

    func status() async throws -> BrewMDMRootHelperOutcome {
        callCount += 1
        return reply
    }
}

private enum DaemonStatusFixtureError: Error {
    case unavailable
}

private struct DaemonStatusClientFixture: BrewMDMDaemonStatusRequesting {
    private let result: Result<BrewMDMDaemonStatusSnapshot, Error>

    init(_ snapshot: BrewMDMDaemonStatusSnapshot) {
        result = .success(snapshot)
    }

    init(error: Error) {
        result = .failure(error)
    }

    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        try result.get()
    }
}
