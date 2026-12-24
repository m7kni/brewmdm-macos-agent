import BrewMDMBuild
import Foundation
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

    @Test("CLI executable routes the fixed diagnostics export command")
    func executableExportsDiagnosticsBundle() async {
        let result = await BrewMDMCLIExecutable.run(
            arguments: ["export-diagnostics"],
            signingInfo: CLISigningInfoFixture(.init(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier
            )),
            clientFactory: { _ in
                DaemonStatusClientFixture(BrewMDMDaemonStatusSnapshot(state: .enrolled))
            }
        )

        #expect(result.exitStatus == 0)
        #expect(result.standardOutput.hasPrefix("BrewMDM diagnostics bundle v1\n"))
        #expect(result.standardOutput.contains("[recent agent logs]"))
    }
    @Test("only the implemented fixed support subcommands are accepted; path and argv tricks are rejected")
    func parsesFixedCommands() throws {
        #expect(try BrewMDMCLICommand.parse(arguments: ["status"]) == .status)
        #expect(try BrewMDMCLICommand.parse(arguments: ["doctor"]) == .doctor)
        #expect(try BrewMDMCLICommand.parse(arguments: ["doctor", "--json"]) == .doctorJSON)
        #expect(
            try BrewMDMCLICommand.parse(arguments: ["export-diagnostics"])
                == .exportDiagnostics
        )
        #expect(throws: BrewMDMCLIError.invalidInvocation) {
            try BrewMDMCLICommand.parse(arguments: ["run", "/bin/sh"])
        }
        #expect(throws: BrewMDMCLIError.invalidInvocation) {
            try BrewMDMCLICommand.parse(arguments: ["status", "/tmp/anything"])
        }
    }

    @Test("diagnostics export is one bounded artifact with the closed collection")
    func exportsClosedDiagnosticsBundle() async {
        let result = await BrewMDMDiagnosticsBundleCLI(
            client: DaemonClientFixture(.success(.init(appliedPolicyRevision: 42))),
            collectLogs: {
                BrewMDMDiagnosticsLogCapture(
                    level: .debug,
                    text: "2026-08-25 event=policy-converged secret=token user=alice\n"
                        + "2026-08-25 event=daemon-started protocol-revision=abc\n"
                )
            },
            now: { 1_785_751_801 },
            versions: BrewMDMDiagnosticsBundleVersions(
                agentVersion: "0.3.0-wave67.test",
                cliVersion: "0.3.0-wave67.test",
                appVersion: "0.3.0-wave67.test",
                daemonVersion: "0.3.0-wave67.test",
                protocolRevision: "protocol-test",
                operatingSystem: "macOS 26.0"
            )
        ).run()

        #expect(result.exitStatus == 0)
        #expect(result.standardOutput.contains("BrewMDM diagnostics bundle v1"))
        #expect(result.standardOutput.contains("diagnostics-level: debug"))
        #expect(result.standardOutput.contains("[status snapshot]"))
        #expect(result.standardOutput.contains("state: enrolled"))
        #expect(result.standardOutput.contains("snapshot-stale: not-supplied"))
        #expect(result.standardOutput.contains("[applied policy]"))
        #expect(result.standardOutput.contains("revision-id: 42"))
        #expect(result.standardOutput.contains("[versions]"))
        #expect(result.standardOutput.contains("protocol-revision: protocol-test"))
        #expect(result.standardOutput.contains("[recent agent logs]"))
        #expect(result.standardOutput.contains("event=policy-converged"))
        #expect(!result.standardOutput.contains("secret=token"))
        #expect(!result.standardOutput.contains("user=alice"))
        for exclusion in BrewMDMDiagnosticsBundle.exclusionList {
            #expect(result.standardOutput.contains("- " + exclusion))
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
            "brew-resolves-to-managed-command",
            "homebrew-reachable", "last-successful-check-in",
        ] {
            #expect(passing.standardOutput.contains("PASS \(name):"))
        }
        // Reachability is never claimed: doctor says plainly it did not test it.
        #expect(passing.standardOutput.contains("NOTE control-plane-reachability: not tested"))
        #expect(!passing.standardOutput.contains("PASS control-plane-reachab"))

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
        let failingLines = failing.standardOutput.split(separator: "\n")
        #expect(failingLines.filter { !$0.hasPrefix("FAIL ") }.allSatisfy {
            $0.hasPrefix("NOTE control-plane-reachability:")
        })
        #expect(failingLines.filter { $0.hasPrefix("FAIL ") }.count == 7)
    }

    @Test("a waiting report leaves the Mac enrolled for doctor")
    func doctorTreatsWaitingReportAsEnrolled() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.notConverging(reason: .reportDeliveryWaiting)
        let result = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(snapshot),
            isExecutable: { _ in true }
        ).run()

        #expect(result.standardOutput.contains("PASS daemon-running-and-enrolled:"))
        #expect(result.standardOutput.contains("PASS policy-trust-state-present:"))
    }

    @Test("doctor does not claim an active policy the daemon never reported")
    func doctorDoesNotClaimUnreportedPolicy() async throws {
        let result = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(BrewMDMDaemonStatusSnapshot(state: .enrolled)),
            isExecutable: { _ in true }
        ).run()
        #expect(result.standardOutput.contains("PASS policy-trust-state-present:"))
        #expect(!result.standardOutput.contains("trusted policy is active"))
    }

    @Test("doctor tells no assigned policy apart from one that could not be verified", arguments: [
        (BrewMDMDaemonPolicyState.active, "PASS policy-trust-state-present: trusted policy is active", Int32(0)),
        (BrewMDMDaemonPolicyState.notAssigned, "PASS policy-trust-state-present: no policy is assigned to this Mac", Int32(0)),
        (BrewMDMDaemonPolicyState.unverified, "FAIL policy-trust-state-present: the package policy could not be verified", Int32(1)),
    ])
    func doctorReportsPolicyState(state: BrewMDMDaemonPolicyState, line: String, exitStatus: Int32) async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .notEvaluated,
            activeOperation: nil,
            recentOperation: nil
        )
        let result = await BrewMDMDoctorCLI(
            client: PolicyStateClientFixture(snapshot: snapshot, state: state),
            isExecutable: { _ in true }
        ).run()
        #expect(result.standardOutput.contains(line))
        #expect(result.exitStatus == exitStatus)
    }

    @Test("doctor fails path-shim-intact when only the packaged launcher template exists")
    func doctorRequiresActivePathShimLauncher() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: nil
        )
        let templateOnly = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(snapshot),
            isExecutable: { $0 != "/opt/brewmdm/bin/brew" }
        ).run()

        #expect(templateOnly.exitStatus == 1)
        #expect(templateOnly.standardOutput.contains("FAIL path-shim-intact:"))

        let missingPathActivation = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(snapshot),
            isExecutable: { _ in true },
            pathActivationActive: { false }
        ).run()
        #expect(missingPathActivation.exitStatus == 1)
        #expect(missingPathActivation.standardOutput.contains("FAIL path-shim-intact:"))
    }

    @Test("doctor path activation check accepts only the exact two-line regular file")
    func doctorPathActivationFileValidation() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("brewmdm-doctor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let valid = directory.appendingPathComponent("00-brewmdm")
        try BrewMDMDoctorCLI.expectedPathActivation.write(to: valid)
        #expect(BrewMDMDoctorCLI.hasActivePathFile(at: valid.path))

        let wrongOrder = directory.appendingPathComponent("wrong")
        try Data("/opt/homebrew/bin\n/opt/brewmdm/bin\n".utf8).write(to: wrongOrder)
        #expect(!BrewMDMDoctorCLI.hasActivePathFile(at: wrongOrder.path))

        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: valid)
        #expect(!BrewMDMDoctorCLI.hasActivePathFile(at: link.path))

        let absent = directory.appendingPathComponent("absent")
        #expect(!BrewMDMDoctorCLI.hasActivePathFile(at: absent.path))
    }

    @Test("an old check-in is reported with its age and never as current reachability")
    func doctorOldCheckInIsNotReachability() async throws {
        let checkedIn: UInt64 = 1_785_751_800
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: checkedIn,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: nil
        )
        let threeDaysLater = checkedIn + 3 * 86_400 + 5
        let human = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(snapshot),
            now: { threeDaysLater },
            isExecutable: { _ in true }
        ).run()
        #expect(human.standardOutput.contains(
            "PASS last-successful-check-in: at \(checkedIn) (unix seconds), 3d ago"
        ))
        #expect(!human.standardOutput.contains("control-plane-reachable"))
        #expect(human.standardOutput.contains("NOTE control-plane-reachability: not tested"))
        // Daemon and Homebrew checks stay separate results.
        #expect(human.standardOutput.contains("PASS daemon-running-and-enrolled:"))
        #expect(human.standardOutput.contains("PASS homebrew-reachable:"))

        let json = await BrewMDMDoctorCLI(
            client: DaemonStatusClientFixture(snapshot),
            json: true,
            now: { threeDaysLater },
            isExecutable: { _ in true }
        ).run()
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(json.standardOutput.utf8)) as? [String: Any]
        )
        let lastCheckIn = try #require(object["lastCheckIn"] as? [String: Any])
        #expect((lastCheckIn["at"] as? NSNumber)?.uint64Value == checkedIn)
        #expect((lastCheckIn["ageSeconds"] as? NSNumber)?.uint64Value == 3 * 86_400 + 5)
        let checks = try #require(object["checks"] as? [[String: String]])
        let reachability = try #require(checks.first { $0["name"] == "control-plane-reachability" })
        #expect(reachability["status"] == "not-tested")
        #expect(!checks.contains { $0["name"] == "control-plane-reachable" })
    }

    @Test("the CLI does not interpret a denied helper reply")
    func deniedReplyHasNoDetail() async {
        let client = CLIClientFixture(reply: .denied)
        let shim = BrewMDMCLI(client: client)

        let result = await shim.run(arguments: ["status"])

        #expect(result == .denied)
        #expect(client.callCount == 1)
    }

    @Test("status never offers an expired code or its verification link")
    func expiredEnrollmentLocator() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: false
        )
        let result = await BrewMDMEnrollmentStatusCLI(
            client: DaemonStatusClientFixture(snapshot),
            now: { Date(timeIntervalSince1970: 1_785_751_800) }
        ).run()
        #expect(result.exitStatus != 0)
        #expect(result.standardOutput.contains("expired"))
        #expect(!result.standardOutput.contains("01HJKMNP"))
        #expect(!result.standardOutput.contains("https://"))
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
            client: DaemonStatusClientFixture(snapshot),
            now: { Date(timeIntervalSince1970: 1_785_751_799) }
        ).run()

        #expect(result.exitStatus == 0)
        #expect(result.standardOutput.hasPrefix(variantPrefix))
        #expect(result.standardOutput.contains("Current enrollment code: 01HJKMNP"))
        #expect(result.standardOutput.contains("https://brewmdm.uk/activate-device?code=01HJKMNP"))
        #expect(result.standardOutput.contains("Expires at: 2026-08-03T10:10:00Z"))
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
            client: DaemonStatusClientFixture(snapshot),
            now: { Date(timeIntervalSince1970: 1_785_751_799) }
        ).run()

        #expect(result.standardOutput.contains("Enrollment code rotated."))
        #expect(result.standardOutput.contains("The previous code is invalid."))
        #expect(result.standardOutput.contains("Current enrollment code: 01HJKMNP"))
    }

    @Test("enrollment status exposes only closed non-secret states")
    func presentsClosedStates() async {
        let states: [(BrewMDMDaemonStatusState, String, Int32)] = [
            (.starting, variantPrefix + "enrollment starting\n", 0),
            (.notConfigured, variantPrefix + "enrollment not configured\n", 0),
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

private struct PolicyStateClientFixture: BrewMDMDaemonStatusRequesting, BrewMDMDaemonPolicyStateRequesting {
    let snapshot: BrewMDMDaemonStatusSnapshot
    let state: BrewMDMDaemonPolicyState

    func status() async throws -> BrewMDMDaemonStatusSnapshot { snapshot }
    func policyState() async throws -> BrewMDMDaemonPolicyState? { state }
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
