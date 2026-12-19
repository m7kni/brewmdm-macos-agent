import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("Versioned formula admission and execution")
struct HomebrewVersionCeilingTests {
    private let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
    private let dependency = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/libidn2")

    @Test("equal revision and lower dependency pass; the final child cannot upgrade off-plan capped packages")
    func constrainedFormulaLaunch() async throws {
        let answer = try metadata()
        let process = CeilingProcess(answers: [answer, answer])
        let bound = try await executor(process).admitting(plan: plan, ceilings: ceilings, revalidatePolicy: {})
        try await bound.execute(operation: .install, target: target)
        let query = ["info", "--json=v2", "--formula", dependency.identity, target.identity]
        let deps = ["deps", "--full-name", "--formula", "--include-implicit", "--include-build", "--include-optional", target.identity]
        #expect(await process.commands == [query, deps, query, deps, ["install", "--formula", "--force-bottle", target.identity]])
        let environment = await process.launchEnvironment
        #expect(environment["HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK"] == "1")
        #expect(environment["HOMEBREW_FORBIDDEN_FORMULAE"] == "other")
        #expect(environment["HOMEBREW_FORBIDDEN_CASKS"] == "fixture-app")
    }

    @Test("an above-ceiling target fails admission; changed, missing or uncertain versions fail at execution")
    func refusedFormulaLaunch() async throws {
        let early = try CeilingProcess(answers: [metadata(revision: 4)])
        await #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
            try await executor(early).admitting(plan: plan, ceilings: ceilings, revalidatePolicy: {})
        }
        #expect(await early.launchEnvironment.isEmpty)
        for changed in try [
            metadata(revision: 4), metadata(dependencyVersion: "2.10"), metadata(dependencyVersion: "latest"),
            metadata(installedDependency: "2.10"),
            metadata(dependencyVersion: "1.2-beta"), metadata(dependencyVersion: "1_1"),
            HomebrewFormulaMetadataFixture.json(bottles: [:]),
        ] {
            let process = try CeilingProcess(answers: [metadata(), changed])
            let bound = try await executor(process).admitting(plan: plan, ceilings: ceilings, revalidatePolicy: {})
            await #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
                try await bound.execute(operation: .install, target: target)
            }
            #expect(await process.launchEnvironment.isEmpty)
        }
    }

    @Test("a stable upgrade must not reuse a capped keg missing from the old receipt", arguments: [false, true])
    func dependencyMissingFromReceipt(changesAtLaunch: Bool) async throws {
        let answer = try metadata()
        let process = CeilingProcess(
            answers: [answer, answer],
            candidateDependencies: changesAtLaunch ? ["libidn2\n", "libidn2\nother\n"] : ["libidn2\nother\n"]
        )
        let runner = MacOSHomebrewProcessRunner(
            executor: process,
            makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: NSTemporaryDirectory()) }
        )
        let receipt = try await MacOSHomebrewDependencyPlanPredictor(runner: runner).predict(
            operation: .upgrade, target: target
        )
        #expect(receipt.references == [dependency, target])
        if changesAtLaunch {
            let bound = try await executor(process).admitting(plan: receipt, ceilings: ceilings, revalidatePolicy: {})
            await #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
                try await bound.execute(operation: .upgrade, target: target)
            }
        } else {
            await #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
                try await executor(process).admitting(plan: receipt, ceilings: ceilings, revalidatePolicy: {})
            }
        }
        #expect(await process.launchEnvironment.isEmpty)
    }

    @Test("a policy change during final resolution prevents a formula upgrade")
    func supersededAdmission() async throws {
        let answer = try metadata()
        let process = CeilingProcess(answers: [answer, answer])
        var upgrade = plan
        upgrade.operation = .upgrade
        let bound = try await executor(process).admitting(plan: upgrade, ceilings: ceilings) {
            throw HomebrewMutationProcessError.invalidDependencyPlan
        }
        await #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
            try await bound.execute(operation: .upgrade, target: target)
        }
        #expect(await process.launchEnvironment.isEmpty)
    }

    @Test("a target-only cask plan is not execution-binding")
    func caskUpgradeCannotProveDependencies() async throws {
        let process = CeilingProcess(answers: [])
        let app = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/fixture-app")
        await #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
            try await executor(process).admitting(
                plan: .init(operation: .upgrade, target: app, references: [app]), ceilings: ceilings, revalidatePolicy: {}
            )
        }
        #expect(await process.commands.isEmpty)
    }

    private var plan: HomebrewDependencyPlanV2 {
        .init(operation: .install, target: target, references: [dependency, target])
    }

    private var ceilings: [VersionCeilingV1] {
        [
            .init(package: .init(kind: .cask, identity: "homebrew/cask/fixture-app"), maximumVersion: "1"),
            .init(package: .init(kind: .formula, identity: dependency.identity), maximumVersion: "2.9"),
            .init(package: .init(kind: .formula, identity: "homebrew/core/other"), maximumVersion: "1"),
            .init(package: .init(kind: .formula, identity: target.identity), maximumVersion: "1.25_3"),
        ]
    }

    private func executor(_ process: CeilingProcess) -> MacOSHomebrewFixedOperationExecutor {
        let root = NSTemporaryDirectory() + UUID().uuidString
        return MacOSHomebrewFixedOperationExecutor(runner: MacOSHomebrewProcessRunner(
            executor: process,
            makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: NSTemporaryDirectory()) },
            brewEnvironment: HomebrewMirrorBrewEnvironmentCheck(
                locations: .init(systemFile: root + "/brew.env", prefix: root, usrLocalBrew: root + "/brew"),
                reporter: RecordingBrewEnvironmentRefusals()
            )
        ))
    }

    private func metadata(revision: Int = 3, dependencyVersion: String = "2.8", installedDependency: String? = nil) throws -> Data {
        func row(_ name: String) throws -> [String: Any] {
            let bytes = try HomebrewFormulaMetadataFixture.json(name: name, bottles: [:])
            let root = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            return try #require((root["formulae"] as? [[String: Any]])?.first)
        }
        var wget = try row("wget")
        wget["revision"] = revision
        wget["dependencies"] = ["libidn2"]
        var library = try row("libidn2")
        library["versions"] = ["stable": dependencyVersion]
        library["dependencies"] = [String]()
        if let installedDependency { library["installed"] = [["version": installedDependency]] }
        return try JSONSerialization.data(withJSONObject: ["formulae": [wget, library], "casks": [Any]()])
    }
}

private actor CeilingProcess: HomebrewProcessExecuting {
    private var answers: [Data]
    private(set) var commands = [[String]]()
    private(set) var launchEnvironment = [String: String]()

    private var candidateDependencies: [String]

    init(answers: [Data], candidateDependencies: [String] = ["libidn2\n", "libidn2\n"]) {
        self.answers = answers
        self.candidateDependencies = candidateDependencies
    }

    func execute(specification: HomebrewProcessSpecification, environment: [String: String]) throws -> Data {
        commands.append(specification.arguments)
        if specification.arguments.first == "deps" {
            // Full-name and formula alone select the receipt on an installed target.
            if specification.arguments == ["deps", "--full-name", "--formula", "homebrew/core/wget"] {
                return Data("libidn2\n".utf8)
            }
            guard specification.arguments.contains("--include-implicit"), !candidateDependencies.isEmpty else {
                throw CocoaError(.featureUnsupported)
            }
            return Data(candidateDependencies.removeFirst().utf8)
        }
        if specification.arguments.first == "info" {
            guard !answers.isEmpty else { throw CocoaError(.fileReadUnknown) }
            return answers.removeFirst()
        }
        launchEnvironment = environment
        return Data()
    }
}
