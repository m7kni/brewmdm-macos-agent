import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import XCTest

final class HomebrewDependencyEdgeCollectorTests: XCTestCase {
    func testCollectKeepsDeclaredAndInstalledDependenciesDistinct() async throws {
        let runner = DependencyRunner(
            declared: ["homebrew/core/curl\n", "homebrew/core/zlib\n"],
            installed: ["homebrew/core/zlib\n"]
        )
        let collector = HomebrewDependencyEdgeCollector(
            runner: runner,
            clock: FixedDependencyClock()
        )

        let report = try await collector.collect(formulae: [try identity("git")])

        XCTAssertEqual(report.collectedAt, "2026-08-11T12:00:00Z")
        let expected = try JSONDecoder().decode(
            [HomebrewDependencyPackageV1].self,
            from: Data(#"[{"identity":{"tap":"homebrew/core","token":"git"},"declaredDependencies":[{"tap":"homebrew/core","token":"curl"},{"tap":"homebrew/core","token":"zlib"}],"installedDependencies":[{"tap":"homebrew/core","token":"zlib"}]}]"#.utf8)
        )
        XCTAssertEqual(report.packages, expected)
        let commands = await runner.commands
        XCTAssertEqual(commands, ["declared:homebrew/core/git", "installed:homebrew/core/git"])
        XCTAssertNoThrow(try HomebrewDependencyEdgesProtocolV1.decode(JSONEncoder().encode(report)))
    }

    func testCollectAcceptsShortCoreNamesFromBrewDeps() async throws {
        let runner = DependencyRunner(
            declared: ["fixture-tools/fixture-tap/demo-lib\n", "zlib\n"],
            installed: ["zlib\n"]
        )
        let collector = HomebrewDependencyEdgeCollector(
            runner: runner,
            clock: FixedDependencyClock()
        )
        let target = try identity("git")

        let report = try await collector.collect(formulae: [target])

        let package = try XCTUnwrap(report.packages.first)
        XCTAssertEqual(package.identity, target)
        XCTAssertEqual(package.declaredDependencies, [
            try identity("demo-lib", tap: "fixture-tools/fixture-tap"),
            try identity("zlib"),
        ])
        XCTAssertEqual(package.installedDependencies, [try identity("zlib")])
    }

    func testCollectAsksForManyFormulaeInOneCommand() async throws {
        let formulae = try (0 ..< 300).map { try identity("formula-\($0)") }
        let runner = GroupedDependencyRunner(
            declared: { ["formula-\($0)-library", "zlib"] }, installed: { $0 == 7 ? [] : ["zlib"] }
        )
        let collector = HomebrewDependencyEdgeCollector(runner: runner, clock: FixedDependencyClock())

        let report = try await collector.collect(formulae: formulae)

        XCTAssertEqual(report.packages.map(\.identity), formulae)
        XCTAssertEqual(report.packages[299].declaredDependencies, [try identity("formula-299-library"), try identity("zlib")])
        XCTAssertEqual(report.packages[299].installedDependencies, [try identity("zlib")])
        XCTAssertEqual(report.packages[7].installedDependencies, [])
        // Two commands for each observation: 300 formulae pass the size of one batch.
        let commandCount = await runner.commandCount
        XCTAssertEqual(commandCount, 4)
    }

    /// One formula on its own is listed sorted and without repeats, so the
    /// report must not change when Homebrew lists it with others.
    func testCollectSortsAndDeduplicatesGroupedDependencies() async throws {
        let runner = ScriptedDependencyRunner(grouped: "git: zlib fixture-tools/fixture-tap/demo-lib zlib curl\n", single: nil)
        let collector = HomebrewDependencyEdgeCollector(runner: runner, clock: FixedDependencyClock())

        let report = try await collector.collect(formulae: [try identity("git")])

        XCTAssertEqual(report.packages.first?.declaredDependencies, [
            try identity("curl"),
            try identity("demo-lib", tap: "fixture-tools/fixture-tap"),
            try identity("zlib"),
        ])
    }

    /// Homebrew prints the current name of a renamed formula.
    func testCollectAsksAgainForAFormulaListedUnderAnotherName() async throws {
        let runner = ScriptedDependencyRunner(grouped: "new-name: curl\n", single: "zlib\n")
        let collector = HomebrewDependencyEdgeCollector(runner: runner, clock: FixedDependencyClock())

        let report = try await collector.collect(formulae: [try identity("old-name")])

        XCTAssertEqual(report.packages.map(\.identity), [try identity("old-name")])
        XCTAssertEqual(report.packages.first?.declaredDependencies, [try identity("zlib")])
    }

    func testCollectRejectsMalformedGroupedOutput() async throws {
        let git = try identity("git")
        for output in [
            "git zlib\n", "git: invalid/two-components\n", "git: zlib\ngit: curl\n", ": zlib\n",
            "git: example/tools/item/\u{301}extra\n",
        ] {
            let runner = ScriptedDependencyRunner(grouped: output, single: nil)
            let collector = HomebrewDependencyEdgeCollector(runner: runner, clock: FixedDependencyClock())
            await XCTAssertThrowsErrorAsync(try await collector.collect(formulae: [git])) { error in
                XCTAssertEqual(error as? HomebrewDependencyEdgeCollectorError, .invalidDependencyOutput, output)
            }
        }
    }

    func testCollectRunsNothingForAnEmptyInventory() async throws {
        let runner = DependencyRunner(declared: [], installed: [])
        let collector = HomebrewDependencyEdgeCollector(runner: runner, clock: FixedDependencyClock())

        let report = try await collector.collect(formulae: [])

        XCTAssertEqual(report.packages, [])
        let commands = await runner.commands
        XCTAssertEqual(commands, [])
    }

    func testCollectRejectsMoreThanProtocolMaximumBeforeRunningCommands() async {
        let runner = DependencyRunner(declared: [], installed: [])
        let collector = HomebrewDependencyEdgeCollector(runner: runner, clock: FixedDependencyClock())
        let formulae = (0 ... Int(HomebrewDependencyEdgesLimitsV1.maximumPackageRecords)).map {
            try! identity("formula-\($0)")
        }

        await XCTAssertThrowsErrorAsync(try await collector.collect(formulae: formulae)) { error in
            XCTAssertEqual(error as? HomebrewDependencyEdgeCollectorError, .tooManyPackages)
        }
        let commands = await runner.commands
        XCTAssertEqual(commands, [])
    }
}

private actor DependencyRunner: HomebrewDependencyCommandRunning {
    let declared: [String]
    let installed: [String]
    private(set) var commands: [String] = []

    init(declared: [String], installed: [String]) {
        self.declared = declared
        self.installed = installed
    }

    func dependencies(for formula: String, observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        switch observation {
        case .declared:
            commands.append("declared:\(formula)")
            return HomebrewCommandOutput(stdout: Data(declared.joined().utf8))
        case .installed:
            commands.append("installed:\(formula)")
            return HomebrewCommandOutput(stdout: Data(installed.joined().utf8))
        }
    }

    func dependencies(forEach formulae: [String], observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        commands.append((observation == .declared ? "declared:" : "installed:") + formulae.joined(separator: " "))
        let names = (observation == .declared ? declared : installed).map { $0.trimmingCharacters(in: .newlines) }
        return groupedOutput(formulae) { _ in names }
    }
}

/// Dependencies chosen by the number at the end of each formula's name.
private actor GroupedDependencyRunner: HomebrewDependencyCommandRunning {
    private let declared: @Sendable (Int) -> [String]
    private let installed: @Sendable (Int) -> [String]
    private(set) var commandCount = 0

    init(declared: @escaping @Sendable (Int) -> [String], installed: @escaping @Sendable (Int) -> [String]) {
        self.declared = declared
        self.installed = installed
    }

    func dependencies(for formula: String, observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        commandCount += 1
        return HomebrewCommandOutput(stdout: Data(names(formula, observation).map { $0 + "\n" }.joined().utf8))
    }

    func dependencies(forEach formulae: [String], observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        commandCount += 1
        return groupedOutput(formulae) { names($0, observation) }
    }

    private func names(_ formula: String, _ observation: HomebrewDependencyObservation) -> [String] {
        let index = Int(formula.split(separator: "-").last ?? "") ?? -1
        return observation == .declared ? declared(index) : installed(index)
    }
}

/// Fixed output for each form of the command. The one-formula form fails when
/// the test does not expect it.
private struct ScriptedDependencyRunner: HomebrewDependencyCommandRunning {
    private struct UnexpectedCommand: Error {}
    let grouped: String
    let single: String?

    func dependencies(for formula: String, observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        guard let single else { throw UnexpectedCommand() }
        return HomebrewCommandOutput(stdout: Data(single.utf8))
    }

    func dependencies(forEach formulae: [String], observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        HomebrewCommandOutput(stdout: Data(grouped.utf8))
    }
}

/// As `brew deps --for-each --full-name` prints it: core formulae without
/// their tap, and a trailing space where there are no dependencies.
private func groupedOutput(_ formulae: [String], _ dependencies: (String) -> [String]) -> HomebrewCommandOutput {
    let lines = formulae.map { formula in
        let name = formula.hasPrefix("homebrew/core/") ? String(formula.dropFirst("homebrew/core/".count)) : formula
        return "\(name): \(dependencies(formula).joined(separator: " "))\n"
    }
    return HomebrewCommandOutput(stdout: Data(lines.joined().utf8))
}

private struct FixedDependencyClock: HomebrewInventoryClock {
    func now() async -> Date {
        Date(timeIntervalSince1970: 1_786_449_600)
    }
}

private func identity(_ token: String, tap: String = "homebrew/core") throws -> HomebrewFormulaIdentityV1 {
    try JSONDecoder().decode(HomebrewFormulaIdentityV1.self, from: Data("{\"tap\":\"\(tap)\",\"token\":\"\(token)\"}".utf8))
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ handler: (any Error) -> Void
) async {
    do {
        _ = try await expression()
        XCTFail("expected error")
    } catch {
        handler(error)
    }
}
