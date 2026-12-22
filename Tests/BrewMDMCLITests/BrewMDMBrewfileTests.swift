import Foundation
import Testing
@testable import BrewMDMCLI
@testable import BrewMDMXPC

/// macos-agent #687: what is read from a Brewfile without evaluating it, and
/// when `brew bundle` stops.
@Suite("managed brew bundle parsing and stops")
struct BrewMDMBrewfileTests {
    @Test("only plain literal entries outside blocks and conditions are read")
    func readsPlainEntries() {
        let items = BrewMDMBrewfile.parse("""
        =begin
        brew "fixture-commented"
        =end
        brew 'fixture-tool' # trailing comment
        brew("fixture-call")
        brew "fixture-service", restart_service: true,
          link: false
        brew "fixture-conditional" if OS.mac?
        brew "#{name}"
        if OS.linux?
          brew "fixture-linux"
        end
        %w[a b].each do |name|
          brew name
        end
        brew "fixture-after"
        """)
        let entries = items.compactMap { item -> String? in
            guard case .entry(let entry) = item else { return nil }
            return entry.name
        }
        let skipped = items.compactMap { item -> String? in
            guard case .skipped(let reason) = item else { return nil }
            return reason
        }

        #expect(entries == ["fixture-tool", "fixture-call", "fixture-service", "fixture-after"])
        #expect(items.contains(.entry(.init(type: "brew", name: "fixture-service", options: ["restart_service", "link"]))))
        #expect(skipped == [
            "Skipped line 8: it is not a plain Brewfile entry.",
            "Skipped line 9: it is not a plain Brewfile entry.",
            "Skipped brew \"fixture-linux\": it is inside a Ruby block, which is not evaluated.",
        ])
    }

    @Test("an outcome that would refuse every entry stops the bundle")
    func stopsOnUnrecoverableOutcome() async throws {
        let brewfile = try BrewfileScratch("brew \"fixture-first\"\nbrew \"fixture-second\"\n")
        let client = BrewBundleClientFixture(
            outcomes: [.refusedByFleetLocalWritesPolicy, .succeeded],
            reads: [["list", "--formula", "--full-name"]: ""]
        )

        let result = await BrewMDMLocalBrewCLI(client: client, environment: ["HOMEBREW_BUNDLE_NO_UPGRADE": "1"])
            .run(arguments: ["bundle", "install", "--file", brewfile.path])

        #expect(result.exitStatus == EXIT_FAILURE)
        #expect(result.standardOutput.contains("remaining entries were not attempted"))
        #expect(await client.requests().count == 1)
        #expect(await client.readArguments() == [["list", "--formula", "--full-name"]])
    }

    @Test("a failed read or a missing Brewfile changes nothing")
    func changesNothingWithoutState() async throws {
        let brewfile = try BrewfileScratch("brew \"fixture-tool\"\n")
        let client = BrewBundleClientFixture(outcomes: [.succeeded])
        let cli = BrewMDMLocalBrewCLI(client: client, environment: [:])

        let unread = await cli.run(arguments: ["bundle", "--file=\(brewfile.path)"])
        let missing = await cli.run(arguments: ["bundle", "--file=\(brewfile.path).absent"])

        for result in [unread, missing] {
            #expect(result.exitStatus == EXIT_FAILURE)
            #expect(result.standardOutput.hasPrefix(BrewMDMLocalBrewCommand.managedPrefix))
        }
        #expect(await client.requests().isEmpty)
    }
}
