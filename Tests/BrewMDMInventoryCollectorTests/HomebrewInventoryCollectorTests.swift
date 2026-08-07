import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import XCTest

final class HomebrewInventoryCollectorTests: XCTestCase {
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

        let snapshot = try await collector.collect(agentVersion: "1.0.0")

        let commandNames = await runner.commandNames
        let runnerCallCount = await runner.callCount
        let clockCallCount = await clock.callCount
        XCTAssertEqual(commandNames, ["inventory", "outdated", "version"])
        XCTAssertEqual(runnerCallCount, 3)
        XCTAssertEqual(clockCallCount, 1)
        XCTAssertEqual(snapshot.collectedAt, "2026-08-02T14:15:16.123Z")
        XCTAssertEqual(snapshot.agentVersion, "1.0.0")
        XCTAssertEqual(
            snapshot.sourceVersions,
            .init(homebrewVersion: "6.0.14", workbrewVersion: nil)
        )
        XCTAssertEqual(snapshot.content.installed.formulae, [])
        XCTAssertEqual(snapshot.content.installed.casks, [])
        XCTAssertEqual(snapshot.content.outdated.formulae, [])
        XCTAssertEqual(snapshot.content.outdated.casks, [])
        XCTAssertEqual(
            snapshot.contentHash,
            try HomebrewInventoryConformance.contentHash(for: snapshot.content)
        )
        XCTAssertNoThrow(try HomebrewInventoryConformance.verify(snapshot))
    }

    func testCollectMapsProjectedContentAndWorkbrewVersion() async throws {
        let inventory = #"""
        {"formulae":[{"name":"wget","tap":"homebrew/core","full_name":"homebrew/core/wget","desc":"Internet file retriever","homepage":"https://www.gnu.org/software/wget/","versions":{"stable":"1.21.5"},"installed":[{"version":"1.21.4","installed_on_request":true}],"linked_keg":"1.21.4","keg_only":false,"pinned":false,"outdated":true}],"casks":[]}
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

        let snapshot = try await collector.collect(agentVersion: "1.0.0")

        XCTAssertEqual(
            snapshot.content.installed.formulae,
            [
                .init(
                    identity: .init(kind: .formula, tap: "homebrew/core", token: "wget"),
                    installed: [.init(version: "1.21.4", installedOnRequest: true)],
                    linkedVersion: "1.21.4",
                    kegOnly: false,
                    pinned: false,
                    outdated: true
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
        XCTAssertEqual(
            snapshot.content.catalogueMetadata,
            [
                .init(
                    kind: .formula,
                    identity: "homebrew/core/wget",
                    displayName: "wget",
                    description: "Internet file retriever",
                    homepage: "https://www.gnu.org/software/wget/",
                    availableVersion: "1.21.5"
                ),
            ]
        )
        let commandNames = await runner.commandNames
        XCTAssertEqual(commandNames, ["inventory", "outdated", "version"])
        XCTAssertNoThrow(try HomebrewInventoryConformance.verify(snapshot))
    }

    func testCollectFailsFastOnInventoryCommandFailureWithoutReadingClockOrVersion() async {
        let runner = RecordingRunner(results: [.failure(LeakingRunnerError("raw inventory secret"))])
        let clock = RecordingClock(date: .distantPast)
        let collector = HomebrewInventoryCollector(runner: runner, clock: clock)

        await assertCollectorError(.inventoryCommandFailed, excluding: "raw inventory secret") {
            _ = try await collector.collect(agentVersion: "1.0.0")
        }

        let commandNames = await runner.commandNames
        let clockCallCount = await clock.callCount
        XCTAssertEqual(commandNames, ["inventory"])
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
            _ = try await collector.collect(agentVersion: "1.0.0")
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
            _ = try await collector.collect(agentVersion: "1.0.0")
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
            _ = try await collector.collect(agentVersion: "1.0.0")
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
            _ = try await collector.collect(agentVersion: "1.0.0")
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
            _ = try await collector.collect(agentVersion: "1.0.0")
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
