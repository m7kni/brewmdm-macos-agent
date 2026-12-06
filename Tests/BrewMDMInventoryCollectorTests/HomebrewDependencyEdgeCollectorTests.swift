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
