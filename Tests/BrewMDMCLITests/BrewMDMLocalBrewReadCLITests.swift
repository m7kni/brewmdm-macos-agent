import Foundation
import Testing
@testable import BrewMDMCLI
@testable import BrewMDMXPC

/// macos-agent #440 AC4: reads that native Homebrew cannot run on the managed
/// prefix are answered by the daemon, and never with ownership advice.
@Suite("managed local brew reads")
struct BrewMDMLocalBrewReadCLITests {
    @Test("brew outdated prints the daemon's answer and keeps its exit status")
    func outdatedIsAnswered() async {
        let client = LocalBrewReadFixture(.answered(output: Data("fixture-tool\n".utf8), exitStatus: 1))
        let result = await BrewMDMLocalBrewCLI(client: client).run(arguments: ["outdated", "fixture-tool"])
        #expect(result == BrewMDMEnrollmentStatusCLIResult(standardOutput: "fixture-tool\n", exitStatus: 1))
        #expect(await client.arguments() == [["outdated", "fixture-tool"]])
    }

    @Test("aliases and leading options reach the same read")
    func aliases() async {
        let client = LocalBrewReadFixture(.answered(output: Data("x\n".utf8), exitStatus: 0))
        let cli = BrewMDMLocalBrewCLI(client: client)
        for arguments in [["-S", "install"], ["abv", "fixture-tool"], ["--verbose", "outdated"], ["ls", "--full-name"]] {
            #expect(await cli.run(arguments: arguments).exitStatus == EXIT_SUCCESS)
        }
        #expect(await client.arguments() == [
            ["search", "install"], ["info", "fixture-tool"], ["outdated", "--verbose"], ["list", "--full-name"],
        ])
    }

    @Test("a terminal gets versions from brew outdated, as native Homebrew shows")
    func terminalShowsVersions() async {
        let client = LocalBrewReadFixture(.answered(output: Data(), exitStatus: 0))
        let cli = BrewMDMLocalBrewCLI(client: client, isTerminal: true)
        for arguments in [["outdated"], ["outdated", "--quiet"], ["outdated", "--json=v2"], ["leaves"]] {
            #expect(await cli.run(arguments: arguments).exitStatus == EXIT_SUCCESS)
        }
        #expect(await client.arguments() == [
            ["outdated", "--verbose"], ["outdated", "--quiet"], ["outdated", "--json=v2"], ["leaves"],
        ])
    }

    @Test("reads that cannot be answered give managed guidance", arguments: [
        ["doctor"], ["dr"], ["home", "fixture-tool"], ["cat", "fixture-tool"], ["bundle", "dump"], ["exec", "fixture-tool"],
        ["info", "/tmp/evil.rb"], ["outdated", "--fetch-HEAD"],
    ])
    func refusals(_ arguments: [String]) async {
        let client = LocalBrewReadFixture(.answered(output: Data(), exitStatus: 0))
        let result = await BrewMDMLocalBrewCLI(client: client).run(arguments: arguments)
        #expect(result.exitStatus == EXIT_FAILURE)
        #expect(result.standardOutput.hasPrefix(BrewMDMLocalBrewCommand.managedPrefix))
        #expect(!result.standardOutput.contains("chown"))
        #expect(await client.arguments().isEmpty)
    }

    @Test("a refused or empty failing read says so", arguments: [
        BrewMDMLocalHomebrewReadResult.refused(.busy), .refused(.notPermitted), .refused(.unavailable), .refused(.failed),
        .answered(output: Data(), exitStatus: 1),
    ])
    func failures(_ answer: BrewMDMLocalHomebrewReadResult) async {
        let result = await BrewMDMLocalBrewCLI(client: LocalBrewReadFixture(answer)).run(arguments: ["info", "fixture-tool"])
        #expect(result.exitStatus == EXIT_FAILURE)
        #expect(result.standardOutput.hasPrefix(BrewMDMLocalBrewCommand.managedPrefix))
    }
}

private actor LocalBrewReadFixture: BrewMDMDaemonLocalHomebrewRequesting, BrewMDMDaemonLocalHomebrewReadRequesting {
    private let answer: BrewMDMLocalHomebrewReadResult
    private var recorded: [[String]] = []

    init(_ answer: BrewMDMLocalHomebrewReadResult) {
        self.answer = answer
    }

    func localHomebrew(_: BrewMDMLocalHomebrewRequest) async throws -> BrewMDMLocalHomebrewOutcome { .failed }

    func localHomebrewRead(_ request: BrewMDMLocalHomebrewRead) async throws -> BrewMDMLocalHomebrewReadResult {
        recorded.append(request.arguments)
        return answer
    }

    func arguments() -> [[String]] { recorded }
}
