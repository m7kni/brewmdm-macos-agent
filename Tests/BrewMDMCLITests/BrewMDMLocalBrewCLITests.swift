import Foundation
import Testing
@testable import BrewMDMCLI
@testable import BrewMDMXPC

/// macos-agent #440: the managed `brew` launcher hands mutating subcommands
/// to the CLI, which forwards a closed request to the daemon and prints the
/// managed-prefix guidance, never Homebrew's ownership advice.
@Suite("managed local brew forwarding CLI")
struct BrewMDMLocalBrewCLITests {
    @Test("update and upgrade forward closed requests; options and cask changes do not")
    func planMapsTheSupportedForms() throws {
        let update = try #require(BrewMDMLocalHomebrewRequest(action: .update))
        let upgradeAll = try #require(BrewMDMLocalHomebrewRequest(action: .upgradeAll))
        let upgradeTool = try #require(BrewMDMLocalHomebrewRequest(action: .upgrade, operand: "fixture-tool"))
        let upgradeLib = try #require(BrewMDMLocalHomebrewRequest(action: .upgrade, operand: "fixture-lib"))
        let install = try #require(BrewMDMLocalHomebrewRequest(action: .install, operand: "fixture-tool"))
        let uninstallCask = try #require(
            BrewMDMLocalHomebrewRequest(action: .uninstall, operand: "fixture-app", cask: true)
        )
        #expect(BrewMDMLocalBrewCommand.plan(["update"]) == .forward([update]))
        #expect(BrewMDMLocalBrewCommand.plan(["up"]) == .forward([update]))
        #expect(BrewMDMLocalBrewCommand.plan(["upgrade"]) == .forward([upgradeAll]))
        #expect(
            BrewMDMLocalBrewCommand.plan(["upgrade", "fixture-tool", "--formula", "fixture-lib"])
                == .forward([upgradeTool, upgradeLib])
        )
        #expect(BrewMDMLocalBrewCommand.plan(["install", "fixture-tool"]) == .forward([install]))
        #expect(BrewMDMLocalBrewCommand.plan(["rm", "--cask", "fixture-app"]) == .forward([uninstallCask]))

        for arguments in [
            [], ["update", "--force"], ["up", "--force"], ["upgrade", "--cask"], ["upgrade", "--greedy"], ["install"],
            ["install", "--cask", "fixture-app"], ["install", "--HEAD", "fixture-tool"],
            ["install", "Fixture-Tool"], ["uninstall", "--cask", "--formula", "fixture-tool"],
            ["reinstall", "fixture-tool"], ["tap", "fixture-org/tools"], ["cleanup"], ["pin", "fixture-tool"],
            ["postinstall", "fixture-tool"], ["fetch", "fixture-tool"], ["update-reset"],
            ["services", "start", "fixture-tool"],
        ] {
            guard case .refuse(let message) = BrewMDMLocalBrewCommand.plan(arguments) else {
                Issue.record("expected a refusal for \(arguments)")
                continue
            }
            #expect(message.hasPrefix(BrewMDMLocalBrewCommand.managedPrefix))
            #expect(message.contains("prefix is managed"))
            #expect(!message.contains("chown"))
            #expect(!message.contains("sudo"))
        }

        for verb in ["postinstall", "fetch", "update-reset", "services"] {
            guard case .refuse(let message) = BrewMDMLocalBrewCommand.plan([verb, "fixture-tool"]) else {
                Issue.record("expected a refusal for \(verb)")
                continue
            }
            #expect(message.contains("\"brew \(verb)\" is not available here."))
            #expect(!message.contains("chown"))
            #expect(!message.contains("sudo"))
        }
    }

    @Test("Homebrew's built-in write aliases keep the same managed admission and refusals")
    func builtInWriteAliasesUseManagedAdmission() async {
        let client = LocalBrewClientFixture(outcomes: [.refusedByFleetLocalWritesPolicy, .succeeded])
        let cli = BrewMDMLocalBrewCLI(client: client)

        let denied = await cli.run(arguments: ["instal", "fixture-tool"])
        let allowed = await cli.run(arguments: ["uninstal", "--cask", "fixture-app"])
        let caskInstall = await cli.run(arguments: ["instal", "--cask", "fixture-app"])
        let postinstall = await cli.run(arguments: ["post_install", "fixture-tool"])

        #expect(denied.exitStatus == EXIT_FAILURE)
        #expect(denied.standardOutput.contains("fleet's local Homebrew writes policy"))
        #expect(allowed.exitStatus == EXIT_SUCCESS)
        #expect(allowed.standardOutput == "BrewMDM uninstalled fixture-app.\n")
        #expect(caskInstall.exitStatus == EXIT_FAILURE)
        #expect(caskInstall.standardOutput.contains("cannot be installed from the command line"))
        #expect(postinstall.exitStatus == EXIT_FAILURE)
        #expect(postinstall.standardOutput.contains("not available here"))
        #expect(await client.actions() == [.install, .uninstall])
    }

    @Test("a local user's brew update and brew upgrade succeed through the daemon")
    func updateAndUpgradeSucceed() async {
        let client = LocalBrewClientFixture(outcomes: [.succeeded, .succeeded])
        let update = await BrewMDMCLIExecutable.run(
            arguments: ["brew", "update"], signingInfo: LocalBrewSigningInfoFixture(),
            localHomebrewClientFactory: { _ in client }
        )
        let upgrade = await BrewMDMCLIExecutable.run(
            arguments: ["brew", "upgrade"], signingInfo: LocalBrewSigningInfoFixture(),
            localHomebrewClientFactory: { _ in client }
        )

        #expect(update.exitStatus == EXIT_SUCCESS)
        #expect(update.standardOutput == "BrewMDM updated Homebrew.\n")
        #expect(upgrade.exitStatus == EXIT_SUCCESS)
        #expect(upgrade.standardOutput == "BrewMDM upgraded the outdated formulae your policy allows.\n")
        #expect(await client.actions() == [.update, .upgradeAll])
    }

    @Test("a denied formula is refused with the managed-prefix message and stops the command")
    func deniedFormulaIsRefused() async {
        let client = LocalBrewClientFixture(outcomes: [.succeeded, .refusedByPolicy, .succeeded])
        let result = await BrewMDMLocalBrewCLI(client: client).run(
            arguments: ["upgrade", "fixture-tool", "fixture-denied", "fixture-later"]
        )

        #expect(result.exitStatus == EXIT_FAILURE)
        #expect(result.standardOutput == "BrewMDM upgraded fixture-tool.\n"
            + BrewMDMLocalBrewCommand.managedPrefix
            + " Your organisation's package policy does not allow this change. Contact your administrator.\n")
        #expect(!result.standardOutput.contains("chown"))
        #expect(await client.actions() == [.upgrade, .upgrade])
    }

    @Test("a formula with nothing to upgrade says so as Homebrew does, and succeeds")
    func currentFormulaIsNotARefusal() async {
        let client = LocalBrewClientFixture(outcomes: [.alreadyCurrent, .succeeded])
        let result = await BrewMDMLocalBrewCLI(client: client).run(arguments: ["upgrade", "hello", "fixture-tool"])

        #expect(result.exitStatus == EXIT_SUCCESS)
        #expect(result.standardOutput == "Warning: hello already installed\nBrewMDM upgraded fixture-tool.\n")
        #expect(await client.actions() == [.upgrade, .upgrade])
    }

    @Test(arguments: [
        BrewMDMLocalHomebrewOutcome.notInstalled, .refusedByPackageMirror, .failed, .busy, .unavailable,
    ])
    func onlyAPolicyRefusalNamesThePackagePolicy(_ outcome: BrewMDMLocalHomebrewOutcome) async {
        let result = await BrewMDMLocalBrewCLI(client: LocalBrewClientFixture(outcomes: [outcome])).run(
            arguments: ["upgrade", "hello"]
        )

        #expect(result.exitStatus == EXIT_FAILURE)
        #expect(result.standardOutput.hasPrefix(BrewMDMLocalBrewCommand.managedPrefix))
        #expect(!result.standardOutput.contains("package policy"))
    }

    @Test("a retryable policy stop does not imply earlier upgrades were rolled back")
    func staleUpgradePreservesProgress() async {
        let client = LocalBrewClientFixture(outcomes: [.policyUnavailable, .succeeded, .policyUnavailable])
        let cli = BrewMDMLocalBrewCLI(client: client)
        let batch = await cli.run(arguments: ["upgrade"])
        let named = await cli.run(arguments: ["upgrade", "fixture-first", "fixture-second", "fixture-third"])
        #expect(named.standardOutput.hasPrefix("BrewMDM upgraded fixture-first.\n"))
        for result in [batch, named] {
            #expect(result.exitStatus == EXIT_FAILURE)
            #expect(result.standardOutput.contains("package policy"))
            #expect(result.standardOutput.contains("completed upgrades remain in place"))
            #expect(result.standardOutput.contains("Try again later"))
            #expect(!result.standardOutput.contains("nothing was changed"))
        }
        #expect(await client.actions() == [.upgradeAll, .upgrade, .upgrade])
    }

    @Test("the local brew refusal names the fleet policy, not a package restriction")
    func fleetRefusalNamesLocalWritesPolicy() async {
        let client = LocalBrewClientFixture(outcomes: [.refusedByFleetLocalWritesPolicy, .refusedByFleetLocalWritesPolicy])
        for command in ["update", "upgrade"] {
            let result = await BrewMDMCLIExecutable.run(
                arguments: ["brew", command], signingInfo: LocalBrewSigningInfoFixture(),
                localHomebrewClientFactory: { _ in client }
            )

            #expect(result.exitStatus == EXIT_FAILURE)
            #expect(result.standardOutput.contains("fleet's local Homebrew writes policy"))
            #expect(!result.standardOutput.contains("package policy"))
        }
        #expect(await client.actions() == [.update, .upgradeAll])
    }

    @Test(arguments: [
        BrewMDMLocalHomebrewOutcome.refusedByPolicy, .policyUnavailable, .notPermitted, .busy, .recordingPending, .failed,
        .unavailable, .notInstalled, .refusedByPackageMirror,
    ])
    func everyUnsuccessfulOutcomeIsManagedGuidance(_ outcome: BrewMDMLocalHomebrewOutcome) async {
        let result = await BrewMDMLocalBrewCLI(client: LocalBrewClientFixture(outcomes: [outcome])).run(
            arguments: ["install", "fixture-tool"]
        )

        #expect(result.exitStatus == EXIT_FAILURE)
        #expect(result.standardOutput.hasPrefix(BrewMDMLocalBrewCommand.managedPrefix))
        #expect(!result.standardOutput.contains("chown"))
    }

    @Test("a daemon that cannot be reached is reported, not bypassed")
    func unreachableDaemonIsUnavailable() async {
        let result = await BrewMDMLocalBrewCLI(client: LocalBrewClientFixture(outcomes: [])).run(arguments: ["update"])

        #expect(result.exitStatus == EXIT_FAILURE)
        #expect(result.standardOutput == BrewMDMLocalBrewCommand.managedPrefix
            + " The BrewMDM service is not available right now, so nothing was changed.\n")
    }

    @Test("leading options on a managed write are refused, never stripped to admit a different command")
    func executableRefusesOptionFirstWrites() async {
        let client = LocalBrewClientFixture(outcomes: [.succeeded])
        for arguments in [["--verbose", "-d", "upgrade"], ["-v", "rm", "fixture-tool"], ["--dry-run", "install", "fixture-tool"]] {
            let result = await BrewMDMCLIExecutable.run(
                arguments: ["brew"] + arguments,
                signingInfo: LocalBrewSigningInfoFixture(),
                localHomebrewClientFactory: { _ in client }
            )
            #expect(result.exitStatus == EXIT_FAILURE)
            #expect(result.standardOutput.hasPrefix(BrewMDMLocalBrewCommand.managedPrefix))
            #expect(!result.standardOutput.contains("chown"))
        }
        #expect(await client.actions().isEmpty)
    }

    @Test("the executable routes brew arguments to the forwarding client")
    func executableRoutesBrew() async throws {
        #expect(try BrewMDMCLICommand.parse(arguments: ["brew", "update"]) == .brew(["update"]))
        let client = LocalBrewClientFixture(outcomes: [.succeeded])
        let result = await BrewMDMCLIExecutable.run(
            arguments: ["brew", "update"],
            signingInfo: LocalBrewSigningInfoFixture(),
            localHomebrewClientFactory: { _ in client }
        )

        #expect(result.exitStatus == EXIT_SUCCESS)
        #expect(result.standardOutput == "BrewMDM updated Homebrew.\n")
        #expect(await client.actions() == [.update])
    }
}

private actor LocalBrewClientFixture: BrewMDMDaemonLocalHomebrewRequesting {
    private var outcomes: [BrewMDMLocalHomebrewOutcome]
    private var recorded: [BrewMDMLocalHomebrewAction] = []

    init(outcomes: [BrewMDMLocalHomebrewOutcome]) {
        self.outcomes = outcomes
    }

    func localHomebrew(_ request: BrewMDMLocalHomebrewRequest) async throws -> BrewMDMLocalHomebrewOutcome {
        recorded.append(request.action)
        guard !outcomes.isEmpty else { throw BrewMDMDaemonStatusClientError.connectionUnavailable }
        return outcomes.removeFirst()
    }

    func actions() -> [BrewMDMLocalHomebrewAction] { recorded }
}

private struct LocalBrewSigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo {
        .init(teamIdentifier: "ABCDE12345", bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier)
    }
}
