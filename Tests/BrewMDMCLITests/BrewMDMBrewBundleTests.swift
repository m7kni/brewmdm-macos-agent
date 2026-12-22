import Foundation
import Testing
@testable import BrewMDMCLI
@testable import BrewMDMXPC

/// macos-agent #687: `brew bundle` on a managed prefix installs through the
/// same daemon requests as `brew install`.
@Suite("managed brew bundle")
struct BrewMDMBrewBundleTests {
    @Test("bundle installs what policy allows, names refusals and skips unsupported entries")
    func installsAllowedEntries() async throws {
        let brewfile = try BrewfileScratch("""
        # A project's usual Brewfile.
        tap "fixture-org/tools"
        brew "fixture-tool"
        brew "fixture-denied"
        brew "fixture-present"
        brew "fixture-old"
        cask "fixture-app"
        cask "fixture-missing-app"
        mas "Fixture Store App", id: 1
        brew "fixture-later"

        """)
        let client = BrewBundleClientFixture(
            outcomes: [.succeeded, .refusedByPolicy, .succeeded, .succeeded],
            reads: [
                ["list", "--formula", "--full-name"]: "fixture-old\nfixture-present\n",
                ["outdated", "--formula", "--quiet"]: "fixture-old\n",
                ["list", "--cask", "--full-name"]: "fixture-app\n",
            ]
        )

        let result = await BrewMDMLocalBrewCLI(client: client).run(arguments: ["bundle", "--file=\(brewfile.path)"])

        let expected = [
            BrewMDMLocalHomebrewRequest(action: .install, operand: "fixture-tool"),
            BrewMDMLocalHomebrewRequest(action: .install, operand: "fixture-denied"),
            BrewMDMLocalHomebrewRequest(action: .upgrade, operand: "fixture-old"),
            BrewMDMLocalHomebrewRequest(action: .install, operand: "fixture-later"),
        ].compactMap { $0 }
        #expect(await client.requests() == expected)
        #expect(result.exitStatus == EXIT_FAILURE)
        let output = result.standardOutput
        #expect(output.contains("BrewMDM installed fixture-tool."))
        #expect(output.contains("fixture-denied: "))
        #expect(output.contains("package policy does not allow"))
        #expect(output.contains("Using fixture-present"))
        #expect(output.contains("BrewMDM upgraded fixture-old."))
        #expect(output.contains("Using fixture-app"))
        #expect(output.contains("fixture-missing-app: "))
        #expect(output.contains("cannot be installed from the command line"))
        #expect(output.contains("Skipped tap \"fixture-org/tools\""))
        #expect(output.contains("Skipped mas \"Fixture Store App\""))
        #expect(output.contains("BrewMDM installed fixture-later."))
    }
}

final class BrewfileScratch {
    private let directory: URL
    let path: String

    init(_ contents: String) throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("brewmdm-bundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("Brewfile")
        try Data(contents.utf8).write(to: file)
        path = file.path
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

actor BrewBundleClientFixture: BrewMDMDaemonLocalHomebrewRequesting, BrewMDMDaemonLocalHomebrewReadRequesting {
    private var outcomes: [BrewMDMLocalHomebrewOutcome]
    private let reads: [[String]: String]
    private var recorded: [BrewMDMLocalHomebrewRequest] = []
    private var recordedReads: [[String]] = []

    init(outcomes: [BrewMDMLocalHomebrewOutcome], reads: [[String]: String] = [:]) {
        self.outcomes = outcomes
        self.reads = reads
    }

    func localHomebrew(_ request: BrewMDMLocalHomebrewRequest) async throws -> BrewMDMLocalHomebrewOutcome {
        recorded.append(request)
        return outcomes.isEmpty ? .unavailable : outcomes.removeFirst()
    }

    func localHomebrewRead(_ request: BrewMDMLocalHomebrewRead) async throws -> BrewMDMLocalHomebrewReadResult {
        recordedReads.append(request.arguments)
        guard let output = reads[request.arguments] else { return .refused(.unavailable) }
        return .answered(output: Data(output.utf8), exitStatus: 0)
    }

    func requests() -> [BrewMDMLocalHomebrewRequest] { recorded }
    func readArguments() -> [[String]] { recordedReads }
}
