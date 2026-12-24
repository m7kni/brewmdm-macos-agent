import BrewMDMBuild
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import XCTest

final class HomebrewInventoryCollectorTests: XCTestCase {
    func testContainmentReusesOnlyThisPassAndStillReadsGreedyCasks() async throws {
        let formula = Data("""
            {"formulae":[{"name":"wget","tap":"homebrew/core","full_name":"wget","desc":"Internet file retriever",\
            "homepage":"https://www.gnu.org/software/wget/","versions":{"stable":"1.21.5"},\
            "installed":[{"version":"1.21.4","installed_on_request":true}],"linked_keg":"1.21.4",\
            "keg_only":false,"pinned":false,"outdated":true}],"casks":[]}
            """.utf8)
        let outdated = Data("""
            {"formulae":[{"name":"wget","installed_versions":["1.21.4"],"current_version":"1.21.5",\
            "pinned":false,"pinned_version":null}],"casks":[]}
            """.utf8)
        let cask = Data("""
            {"formulae":[],"casks":[{"token":"example","tap":"homebrew/cask","name":["Example"],\
            "desc":"Example app","homepage":"https://example.invalid/","installed":"1.0",\
            "outdated":false,"auto_updates":true,"pinned":false,"pinned_version":null}]}
            """.utf8)
        let empty = Data(#"{"formulae":[],"casks":[]}"#.utf8)
        let greedy = Data("""
            {"formulae":[],"casks":[{"name":"example","installed_versions":["1.0"],"current_version":"2.0",\
            "pinned":false,"pinned_version":null}]}
            """.utf8)
        actor PassRunner: HomebrewCommandRunning {
            let inventory: [Data]
            let outdated: [Data]
            var index = -1
            var commandNames: [String] = []

            init(inventory: [Data], outdated: [Data]) {
                self.inventory = inventory
                self.outdated = outdated
            }

            func run(_ command: HomebrewCommand) throws -> HomebrewCommandOutput {
                switch command {
                case .inventory:
                    commandNames.append("inventory")
                    index += 1
                    return .init(stdout: inventory[index])
                case .outdated:
                    commandNames.append("outdated")
                    return .init(stdout: outdated[index])
                case .formulaMetadata:
                    commandNames.append("formula-metadata")
                    return .init(stdout: inventory[index])
                case .version:
                    commandNames.append("version")
                    return .init(stdout: Data("Homebrew 6.0.14\n".utf8))
                }
            }
        }
        let runner = PassRunner(inventory: [formula, cask], outdated: [outdated, empty])
        let clock = RecordingClock(date: Date(timeIntervalSince1970: 1_785_744_000))
        let collector = HomebrewInventoryCollector(runner: runner, clock: clock)
        let first = try await collector.collectForContainment(catalogueFormulaIdentities: ["homebrew/core/wget"]) {
            XCTFail("A formula-only pass already has the complete outdated answer")
            return .init(stdout: empty)
        }
        XCTAssertEqual(first.content.catalogueMetadata.map(\.identity), ["homebrew/core/wget"])
        XCTAssertEqual(first.greedyOutdated, first.content.outdated)
        XCTAssertEqual(first.greedyOutdated.formulae.first?.identity.token, "wget")
        let second = try await collector.collectForContainment(catalogueFormulaIdentities: ["homebrew/core/wget"]) { .init(stdout: greedy) }
        XCTAssertTrue(second.content.installed.formulae.isEmpty)
        XCTAssertTrue(second.content.catalogueMetadata.isEmpty)
        XCTAssertTrue(second.content.outdated.casks.isEmpty)
        XCTAssertEqual(second.greedyOutdated.casks.first?.identity.token, "example")
        let commands = await runner.commandNames
        let timeReads = await clock.callCount
        XCTAssertEqual(commands, ["inventory", "outdated", "inventory", "outdated"])
        XCTAssertEqual(timeReads, 0)
    }

    func testCollectKeepsAnOverBoundLicenceRecordAfterCoreExtraction() async throws {
        // The extracted core retains the captured krb5 fixture and its decoder-level
        // regression. This product-side test needs only the collector seam, so keep
        // its input local instead of reaching into another package's test directory.
        let overBoundLicense = "BSD-2-Clause AND BSD-2-Clause-first-lines AND BSD-3-Clause AND BSD-4-Clause AND Brian-Gladman-2-Clause AND CMU-Mach-nodoc AND FSFULLRWD AND HPND AND HPND-export2-US AND HPND-export-US AND HPND-export-US-acknowledgement AND HPND-export-US-modify AND ISC AND MIT AND MIT-CMU AND OLDAP-2.8 AND OpenVision AND (BSD-2-Clause OR GPL-2.0-or-later)"
        let capture = Data(
            #"{"formulae":[{"name":"krb5","tap":"homebrew/core","installed":[{"version":"1.22.2","installed_on_request":false}],"linked_keg":null,"keg_only":true,"pinned":false,"outdated":false,"license":"\#(overBoundLicense)"}],"casks":[]}"#.utf8
        )
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: capture)),
                .success(.init(stdout: Data(#"{"formulae":[],"casks":[]}"#.utf8))),
                .success(.init(stdout: Data("Homebrew 6.0.18\n".utf8))),
            ]
        )
        let collector = HomebrewInventoryCollector(
            runner: runner,
            clock: RecordingClock(date: try XCTUnwrap(iso8601Date("2026-08-18T22:45:00.000Z")))
        )

        let snapshot = try await collector.collect(
            agentVersion: "1.0.0",
            catalogueFormulaIdentities: []
        )

        let krb5 = try XCTUnwrap(snapshot.content.installed.formulae.first)
        XCTAssertEqual(snapshot.content.installed.formulae.count, 1)
        XCTAssertEqual(krb5.identity.token, "krb5")
        XCTAssertNil(krb5.license)
        XCTAssertTrue(krb5.licenseTruncated)
        XCTAssertNoThrow(try HomebrewInventoryConformance.verify(snapshot))
    }

    func testCollectPreservesTheUnderlyingProjectionFailureDiagnostic() async {
        let invalid = #"{"formulae":[{"name":"broken","tap":null,"installed":[{"version":"1.0","installed_on_request":true}],"linked_keg":"missing","keg_only":false,"pinned":false,"outdated":false}],"casks":[]}"#
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data(invalid.utf8))),
                .success(.init(stdout: Data(#"{"formulae":[],"casks":[]}"#.utf8))),
                .success(.init(stdout: Data("Homebrew 6.0.18\n".utf8))),
            ]
        )
        let collector = HomebrewInventoryCollector(
            runner: runner,
            clock: RecordingClock(date: .distantPast)
        )
        let expected = HomebrewInventoryCollectorError.invalidInventoryProjection(
            .init(.invalidContent, path: ["formulae", "0", "linkedVersion"])
        )

        await assertCollectorError(expected, excluding: "broken") {
            _ = try await collector.collect(
                agentVersion: "1.0.0",
                catalogueFormulaIdentities: []
            )
        }
    }


    func testCollectRunsInventoryOutdatedAndVersionExactlyOnceAndBuildsVerifiedSnapshot() async throws {
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .success(.init(stdout: Data("Homebrew 6.0.14\n".utf8))),
            ]
        )
        let clock = RecordingClock(date: try XCTUnwrap(iso8601Date("2026-08-02T14:15:16.123Z")))
        let collector = HomebrewInventoryCollector(runner: runner, clock: clock)

        let snapshot = try await collector.collect(
            agentVersion: "1.0.0",
            catalogueFormulaIdentities: []
        )

        let commandNames = await runner.commandNames
        let runnerCallCount = await runner.callCount
        let clockCallCount = await clock.callCount
        XCTAssertEqual(commandNames, ["inventory", "outdated", "version"])
        XCTAssertEqual(runnerCallCount, 3)
        XCTAssertEqual(clockCallCount, 1)
        XCTAssertEqual(snapshot.collectedAt, "2026-08-02T14:15:16.123Z")
        XCTAssertEqual(snapshot.agentVersion, "1.0.0")
        XCTAssertEqual(snapshot.endpointUpdateVariant, BrewMDMAgentBuild.variant.endpointUpdateVariant)
        XCTAssertEqual(
            snapshot.sourceVersions,
            .init(homebrewVersion: "6.0.14", workbrewVersion: nil)
        )
        XCTAssertEqual(snapshot.content.installed.formulae, [])
        XCTAssertEqual(snapshot.content.installed.casks, [])
        XCTAssertEqual(snapshot.content.outdated.formulae, [])
        XCTAssertEqual(snapshot.content.outdated.casks, [])
        XCTAssertEqual(snapshot.content.catalogueMetadata, [])
        XCTAssertEqual(
            snapshot.contentHash,
            try HomebrewInventoryConformance.contentHash(for: snapshot.content)
        )
        XCTAssertNoThrow(try HomebrewInventoryConformance.verify(snapshot))
    }

    func testCollectMapsInstalledContentAndWorkbrewVersion() async throws {
        let inventory = #"""
        {"formulae":[{"name":"wget","tap":"homebrew/core","full_name":"homebrew/core/wget","desc":"Internet file retriever","homepage":"https://www.gnu.org/software/wget/","versions":{"stable":"1.21.5"},"installed":[{"version":"1.21.4","installed_on_request":true}],"linked_keg":"1.21.4","keg_only":false,"pinned":false,"outdated":true,"license":"Apache-2.0 OR MIT"}],"casks":[]}
        """#
        let outdated = #"""
        {"formulae":[{"name":"wget","installed_versions":["1.21.4"],"current_version":"1.21.5","pinned":false,"pinned_version":null}],"casks":[]}
        """#
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data(inventory.utf8))),
                .success(.init(stdout: Data(outdated.utf8))),
                .success(.init(stdout: Data("Homebrew 6.0.14\nWorkbrew 1.2.3\n".utf8))),
            ]
        )
        let collector = HomebrewInventoryCollector(
            runner: runner,
            clock: RecordingClock(date: try XCTUnwrap(iso8601Date("2026-08-02T14:15:16.000Z")))
        )

        let snapshot = try await collector.collect(
            agentVersion: "1.0.0",
            catalogueFormulaIdentities: []
        )

        XCTAssertEqual(
            snapshot.content.installed.formulae,
            [
                .init(
                    identity: .init(kind: .formula, tap: "homebrew/core", token: "wget"),
                    installed: [.init(version: "1.21.4", installedOnRequest: true)],
                    linkedVersion: "1.21.4",
                    kegOnly: false,
                    pinned: false,
                    outdated: true,
                    license: "Apache-2.0 OR MIT"
                ),
            ]
        )
        XCTAssertEqual(
            snapshot.content.outdated.formulae,
            [
                .init(
                    identity: .init(kind: .formula, tap: "homebrew/core", token: "wget"),
                    installedVersions: ["1.21.4"],
                    currentVersion: "1.21.5",
                    pinned: false,
                    pinnedVersion: nil
                ),
            ]
        )
        XCTAssertEqual(snapshot.sourceVersions.workbrewVersion, "1.2.3")
        XCTAssertEqual(snapshot.content.catalogueMetadata, [])
        let commandNames = await runner.commandNames
        XCTAssertEqual(commandNames, ["inventory", "outdated", "version"])
        XCTAssertNoThrow(try HomebrewInventoryConformance.verify(snapshot))
    }

    func testCollectKeepsInstalledInventorySeparateFromPolicyEligibleFormulaMetadata() async throws {
        let installed = #"""
        {"formulae":[{"name":"wget","tap":"homebrew/core","full_name":"homebrew/core/wget","desc":"Internet file retriever","homepage":"https://www.gnu.org/software/wget/","versions":{"stable":"1.21.5"},"installed":[{"version":"1.21.4","installed_on_request":true}],"linked_keg":"1.21.4","keg_only":false,"pinned":false,"outdated":false}],"casks":[]}
        """#
        let formulaMetadata = #"""
        {"formulae":[{"name":"hello","tap":"homebrew/core","full_name":"homebrew/core/hello","desc":"Program providing model for GNU coding standards and practices","homepage":"https://www.gnu.org/software/hello/","versions":{"stable":"2.12.2"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false}],"casks":[]}
        """#
        let runner = CatalogueRecordingRunner(
            inventory: Data(installed.utf8),
            formulaMetadata: Data(formulaMetadata.utf8)
        )
        let collector = HomebrewInventoryCollector(
            runner: runner,
            clock: RecordingClock(date: try XCTUnwrap(iso8601Date("2026-08-02T14:15:16.000Z")))
        )

        let snapshot = try await collector.collect(
            agentVersion: "1.0.0",
            catalogueFormulaIdentities: ["homebrew/core/hello"]
        )

        XCTAssertEqual(
            snapshot.content.installed.formulae.map { $0.identity.token },
            ["wget"]
        )
        XCTAssertEqual(snapshot.content.installed.casks, [])
        XCTAssertEqual(
            snapshot.content.catalogueMetadata,
            [
                .init(
                    kind: .formula,
                    identity: "homebrew/core/hello",
                    displayName: "hello",
                    description: "Program providing model for GNU coding standards and practices",
                    homepage: "https://www.gnu.org/software/hello/",
                    availableVersion: "2.12.2",
                    availability: expectedFormulaAvailability(hasBottle: false)
                ),
            ]
        )
        let formulaMetadataIdentities = await runner.formulaMetadataIdentities
        let commandNames = await runner.commandNames
        XCTAssertEqual(formulaMetadataIdentities, [["homebrew/core/hello"]])
        XCTAssertEqual(commandNames, ["inventory", "formula-metadata", "outdated", "version"])
    }

    /// Regression: real `brew info --json=v2` reports built-in-tap packages with a **bare**
    /// `full_name` — `hello`, not `homebrew/core/hello`. Deriving catalogue identity from that
    /// field produced unqualified identities, so the equality guard below rejected the whole
    /// snapshot and the daemon published no inventory at all. The fixture here reproduces the
    /// exact bytes Homebrew emits rather than an idealised tap-qualified form.
    func testCollectQualifiesCatalogueIdentitiesFromRealBareFullNameHomebrewOutput() async throws {
        let installed = #"""
        {"formulae":[{"name":"tree","tap":"homebrew/core","full_name":"tree","desc":"Display directories as trees","homepage":"https://oldmanprogrammer.net/","versions":{"stable":"2.3.2"},"installed":[{"version":"2.3.2","installed_on_request":true}],"linked_keg":"2.3.2","keg_only":false,"pinned":false,"outdated":false}],"casks":[]}
        """#
        let formulaMetadata = #"""
        {"formulae":[{"name":"hello","tap":"homebrew/core","full_name":"hello","desc":"Program providing model for GNU coding standards and practices","homepage":"https://www.gnu.org/software/hello/","versions":{"stable":"2.12.3"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false},{"name":"tree","tap":"homebrew/core","full_name":"tree","desc":"Display directories as trees","homepage":"https://oldmanprogrammer.net/","versions":{"stable":"2.3.2"},"installed":[{"version":"2.3.2","installed_on_request":true}],"linked_keg":"2.3.2","keg_only":false,"pinned":false,"outdated":false}],"casks":[]}
        """#
        let runner = CatalogueRecordingRunner(
            inventory: Data(installed.utf8),
            formulaMetadata: Data(formulaMetadata.utf8)
        )
        let collector = HomebrewInventoryCollector(
            runner: runner,
            clock: RecordingClock(date: try XCTUnwrap(iso8601Date("2026-08-07T12:00:00.000Z")))
        )

        let snapshot = try await collector.collect(
            agentVersion: "1.0.0",
            catalogueFormulaIdentities: ["homebrew/core/hello", "homebrew/core/tree"]
        )

        XCTAssertEqual(
            snapshot.content.catalogueMetadata.map(\.identity),
            ["homebrew/core/hello", "homebrew/core/tree"]
        )
        XCTAssertEqual(
            snapshot.content.catalogueMetadata.map(\.availableVersion),
            ["2.12.3", "2.3.2"]
        )
        XCTAssertNoThrow(try HomebrewInventoryConformance.verify(snapshot))
    }

    func testCollectFailsFastOnInventoryCommandFailureWithoutReadingClockOrVersion() async {
        let runner = RecordingRunner(results: [.failure(LeakingRunnerError("raw inventory secret"))])
        let clock = RecordingClock(date: .distantPast)
        let collector = HomebrewInventoryCollector(runner: runner, clock: clock)

        await assertCollectorError(.inventoryCommandFailed, excluding: "raw inventory secret") {
            _ = try await collector.collect(
                agentVersion: "1.0.0",
                catalogueFormulaIdentities: []
            )
        }

        let commandNames = await runner.commandNames
        let clockCallCount = await clock.callCount
        XCTAssertEqual(commandNames, ["inventory"])
        XCTAssertEqual(clockCallCount, 0)
    }

    func testCollectFailsFastOnFormulaMetadataCommandFailureWithoutReadingClockOrLaterCommands() async {
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .failure(LeakingRunnerError("raw formula metadata secret")),
            ]
        )
        let clock = RecordingClock(date: .distantPast)
        let collector = HomebrewInventoryCollector(runner: runner, clock: clock)

        await assertCollectorError(
            .formulaMetadataCommandFailed,
            excluding: "raw formula metadata secret"
        ) {
            _ = try await collector.collect(
                agentVersion: "1.0.0",
                catalogueFormulaIdentities: ["homebrew/core/hello"]
            )
        }

        let commandNames = await runner.commandNames
        let clockCallCount = await clock.callCount
        XCTAssertEqual(commandNames, ["inventory", "formula-metadata"])
        XCTAssertEqual(clockCallCount, 0)
    }

    func testCollectFailsFastOnVersionCommandFailureWithoutReadingClock() async {
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .failure(LeakingRunnerError("raw version secret")),
            ]
        )
        let clock = RecordingClock(date: .distantPast)
        let collector = HomebrewInventoryCollector(runner: runner, clock: clock)

        await assertCollectorError(.versionCommandFailed, excluding: "raw version secret") {
            _ = try await collector.collect(
                agentVersion: "1.0.0",
                catalogueFormulaIdentities: []
            )
        }

        let commandNames = await runner.commandNames
        let clockCallCount = await clock.callCount
        XCTAssertEqual(commandNames, ["inventory", "outdated", "version"])
        XCTAssertEqual(clockCallCount, 0)
    }

    func testCollectFailsFastOnOutdatedCommandFailureWithoutReadingClockOrVersion() async {
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .failure(LeakingRunnerError("raw outdated secret")),
            ]
        )
        let clock = RecordingClock(date: .distantPast)
        let collector = HomebrewInventoryCollector(runner: runner, clock: clock)

        await assertCollectorError(.outdatedCommandFailed, excluding: "raw outdated secret") {
            _ = try await collector.collect(
                agentVersion: "1.0.0",
                catalogueFormulaIdentities: []
            )
        }

        let commandNames = await runner.commandNames
        let clockCallCount = await clock.callCount
        XCTAssertEqual(commandNames, ["inventory", "outdated"])
        XCTAssertEqual(clockCallCount, 0)
    }

    func testCollectUsesFixedNonLeakingErrorsForSourceFailures() async {
        let rawOutput = "untrusted package inventory and secret"
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data(rawOutput.utf8))),
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .success(.init(stdout: Data("Homebrew 6.0.14\n".utf8))),
            ]
        )
        let collector = HomebrewInventoryCollector(
            runner: runner,
            clock: RecordingClock(date: .distantPast)
        )

        do {
            _ = try await collector.collect(
                agentVersion: "1.0.0",
                catalogueFormulaIdentities: []
            )
            XCTFail("Expected invalid inventory source")
        } catch let error as HomebrewInventoryCollectorError {
            XCTAssertEqual(error, .invalidInventorySource)
            XCTAssertFalse(String(describing: error).contains(rawOutput))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testCollectUsesFixedNonLeakingErrorsForOutdatedSourceFailures() async {
        let rawOutput = "untrusted outdated inventory and secret"
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .success(.init(stdout: Data(rawOutput.utf8))),
                .success(.init(stdout: Data("Homebrew 6.0.14\n".utf8))),
            ]
        )
        let collector = HomebrewInventoryCollector(
            runner: runner,
            clock: RecordingClock(date: .distantPast)
        )

        await assertCollectorError(.invalidInventorySource, excluding: rawOutput) {
            _ = try await collector.collect(
                agentVersion: "1.0.0",
                catalogueFormulaIdentities: []
            )
        }
    }

    func testCollectUsesFixedNonLeakingErrorsForInvalidVersionOutput() async {
        let rawOutput = "untrusted version output and secret"
        let runner = RecordingRunner(
            results: [
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .success(.init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))),
                .success(.init(stdout: Data(rawOutput.utf8))),
            ]
        )
        let collector = HomebrewInventoryCollector(
            runner: runner,
            clock: RecordingClock(date: .distantPast)
        )

        do {
            _ = try await collector.collect(
                agentVersion: "1.0.0",
                catalogueFormulaIdentities: []
            )
            XCTFail("Expected invalid version output")
        } catch let error as HomebrewInventoryCollectorError {
            XCTAssertEqual(error, .invalidVersionOutput)
            XCTAssertFalse(String(describing: error).contains(rawOutput))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}

private actor RecordingRunner: HomebrewCommandRunning {
    private var nextResults: [Result<HomebrewCommandOutput, any Error>]
    private(set) var commands: [HomebrewCommand] = []

    init(results: [Result<HomebrewCommandOutput, any Error>]) {
        nextResults = results
    }

    var callCount: Int { commands.count }

    var commandNames: [String] {
        commands.map { command in
            switch command {
            case .inventory:
                "inventory"
            case .formulaMetadata:
                "formula-metadata"
            case .outdated:
                "outdated"
            case .version:
                "version"
            }
        }
    }

    func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput {
        commands.append(command)
        guard !nextResults.isEmpty else {
            throw LeakingRunnerError("unexpected command")
        }
        return try nextResults.removeFirst().get()
    }
}

private actor CatalogueRecordingRunner: HomebrewCommandRunning {
    private let inventory: Data
    private let formulaMetadata: Data
    private(set) var commands: [HomebrewCommand] = []

    init(inventory: Data, formulaMetadata: Data) {
        self.inventory = inventory
        self.formulaMetadata = formulaMetadata
    }

    var commandNames: [String] {
        commands.map { command in
            switch command {
            case .inventory:
                "inventory"
            case .formulaMetadata:
                "formula-metadata"
            case .outdated:
                "outdated"
            case .version:
                "version"
            }
        }
    }

    var formulaMetadataIdentities: [[String]] {
        commands.compactMap { command in
            guard case .formulaMetadata(let identities) = command else { return nil }
            return identities
        }
    }

    func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput {
        commands.append(command)
        switch command {
        case .inventory:
            return .init(stdout: inventory)
        case .formulaMetadata:
            return .init(stdout: formulaMetadata)
        case .outdated:
            return .init(stdout: Data("{\"formulae\":[],\"casks\":[]}".utf8))
        case .version:
            return .init(stdout: Data("Homebrew 6.0.14\n".utf8))
        }
    }
}

private actor RecordingClock: HomebrewInventoryClock {
    private let date: Date
    private(set) var callCount = 0

    init(date: Date) {
        self.date = date
    }

    func now() async -> Date {
        callCount += 1
        return date
    }
}

private struct LeakingRunnerError: Error, CustomStringConvertible, Sendable {
    let rawOutput: String

    init(_ rawOutput: String) {
        self.rawOutput = rawOutput
    }

    var description: String { rawOutput }
}

private func iso8601Date(_ value: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: value)
}

private func assertCollectorError(
    _ expected: HomebrewInventoryCollectorError,
    excluding rawOutput: String,
    operation: @escaping @Sendable () async throws -> Void
) async {
    do {
        try await operation()
        XCTFail("Expected \(expected)")
    } catch let error as HomebrewInventoryCollectorError {
        XCTAssertEqual(error, expected)
        XCTAssertFalse(String(describing: error).contains(rawOutput))
    } catch {
        XCTFail("Expected \(expected), got \(error)")
    }
}

private func expectedFormulaAvailability(
    hasBottle: Bool
) -> HomebrewInventoryCatalogueAvailabilityV2 {
    #if os(macOS)
    let platform = "macos"
    #else
    let platform = "linux"
    #endif
    #if arch(arm64)
    let architecture = "arm64"
    #else
    let architecture = "x86_64"
    #endif
    return .init(
        platform: platform,
        architecture: architecture,
        status: hasBottle ? "bottle" : "no-bottle",
        bottleTag: hasBottle
            ? "\(architecture)_\(platform == "macos" ? "tahoe" : "linux")"
            : nil
    )
}
