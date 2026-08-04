import Testing
@testable import BrewMDMCLI
@testable import BrewMDMXPC

@Suite("user CLI shim")
struct BrewMDMCLITests {
    @Test("CLI launch derives only the fixed root-helper identity from its own Team ID")
    func launchConfigurationIsFixed() throws {
        let configuration = try BrewMDMCLILaunchConfiguration.make(
            signingInfo: CLISigningInfoFixture(.init(teamIdentifier: "ABCDE12345", bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier))
        )

        #expect(configuration.machServiceName.rawValue == BrewMDMExecutableContract.machServiceName)
        #expect(configuration.rootHelperIdentity.bundleIdentifier == BrewMDMExecutableContract.rootHelperBundleIdentifier)
        #expect(throws: BrewMDMCLILaunchError.unexpectedSelfIdentifier) {
            try BrewMDMCLILaunchConfiguration.make(
                signingInfo: CLISigningInfoFixture(.init(teamIdentifier: "ABCDE12345", bundleIdentifier: "uk.brewmdm.other"))
            )
        }
        #expect(throws: CLISigningInfoFixtureError.failed) {
            try BrewMDMCLILaunchConfiguration.make(signingInfo: CLISigningInfoFixture(error: CLISigningInfoFixtureError.failed))
        }
    }

    @Test("CLI emits fixed non-secret results with fixed exit statuses")
    func fixedResults() {
        #expect(BrewMDMCLIProcessResult.available.standardOutput == "available\n")
        #expect(BrewMDMCLIProcessResult.available.exitStatus == 0)
        #expect(BrewMDMCLIProcessResult.denied.standardOutput == "denied\n")
        #expect(BrewMDMCLIProcessResult.unavailable.standardOutput == "unavailable\n")
        #expect(BrewMDMCLIProcessResult.invalidInvocation.standardOutput == "invalid invocation\n")
    }

    @Test("CLI checks its fixed argv before attempting the signed helper connection")
    func executableUsesFixedArguments() async {
        let unavailable = await BrewMDMCLIExecutable.run(
            arguments: ["status"],
            signingInfo: CLISigningInfoFixture(error: CLISigningInfoFixtureError.failed)
        )
        let invalid = await BrewMDMCLIExecutable.run(
            arguments: ["status", "unexpected"],
            signingInfo: CLISigningInfoFixture(error: CLISigningInfoFixtureError.failed)
        )

        #expect(unavailable == .unavailable)
        #expect(invalid == .invalidInvocation)
    }
    @Test("only the status subcommand is accepted; path and argv tricks are rejected")
    func parsesOnlyStatus() throws {
        #expect(try BrewMDMCLICommand.parse(arguments: ["status"]) == .status)
        #expect(throws: BrewMDMCLIError.invalidInvocation) {
            try BrewMDMCLICommand.parse(arguments: ["run", "/bin/sh"])
        }
        #expect(throws: BrewMDMCLIError.invalidInvocation) {
            try BrewMDMCLICommand.parse(arguments: ["status", "/tmp/anything"])
        }
    }

    @Test("the CLI does not interpret a denied helper reply")
    func deniedReplyHasNoDetail() async {
        let client = CLIClientFixture(reply: .denied)
        let shim = BrewMDMCLI(client: client)

        let result = await shim.run(arguments: ["status"])

        #expect(result == .denied)
        #expect(client.callCount == 1)
    }
}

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
