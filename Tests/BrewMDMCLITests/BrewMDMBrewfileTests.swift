import Foundation
import Testing
@testable import BrewMDMCLI
@testable import BrewMDMXPC

/// macos-agent #687: what is read from a Brewfile without evaluating it, and
/// when `brew bundle` stops.
@Suite("managed brew bundle parsing and stops")
struct BrewMDMBrewfileTests {
    @Test("plain literal entries are read up to the first line that is anything else")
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

        #expect(entries == ["fixture-tool", "fixture-call", "fixture-service"])
        #expect(items.contains(.entry(.init(type: "brew", name: "fixture-service", options: ["restart_service", "link"]))))
        #expect(skipped == ["Skipped everything from line 8: its Ruby cannot be followed without running it."])
    }

    @Test("an entry inside a condition never becomes installable", arguments: [
        "if false\n  1.times do |i| puts i\n  end\n  brew \"fixture-disabled\"\nend",
        "if false\n  [1].each { |i| i }; if true\n  end\n  brew \"fixture-disabled\"\nend",
        "if false\n  text = <<~EOS\n  end\n  EOS\n  brew \"fixture-disabled\"\nend",
        "if false\n  text = \"first\n  end\n  \"\n  brew \"fixture-disabled\"\nend",
        "value = [1].map do |i| i\nend\nif false\n  brew \"fixture-disabled\"\nend",
    ])
    func conditionalEntriesStaySkipped(_ brewfile: String) {
        let entries = BrewMDMBrewfile.parse(brewfile).filter { item in
            if case .entry = item { return true }
            return false
        }
        #expect(entries.isEmpty)
    }

    @Test("the contents of a multiline literal are never read as entries", arguments: [
        "text = <<eos\nbrew \"fixture-disabled\"\neos",
        "text = <<\"eos\"\nbrew \"fixture-disabled\"\neos",
        "text = %q|\nbrew \"fixture-disabled\"\n|",
        "text = %w|a b\nbrew \"fixture-disabled\"\n|",
        "text = %w[a b].first + %q|\nbrew \"fixture-disabled\"\n|",
        "text = \"don't\nbrew 'fixture-disabled'\n\"",
        "text = `\nbrew \"fixture-disabled\"\n`",
        "text = /\nbrew \"fixture-disabled\"\n/",
        "false && \\\nbrew \"fixture-disabled\"",
    ])
    func multilineLiteralsStopTheRead(_ brewfile: String) {
        let items = BrewMDMBrewfile.parse(brewfile)
        #expect(items == [.skipped("Skipped everything from line 1: its Ruby cannot be followed without running it.")])
    }

    @Test("a block that closes before the next entry still stops the read", arguments: [
        "%w[a b].each do |name|\n  brew name\nend",
        "%w(a/b c-d).each do |name|\n  brew name\nend",
        "%i{if end}.each do |name|\n  brew name\nend",
        "[1].each do |i| i end",
    ])
    func closedBlocksStopTheRead(_ block: String) {
        let items = BrewMDMBrewfile.parse(block + "\nbrew \"fixture-after\"")
        #expect(items == [.skipped("Skipped everything from line 1: its Ruby cannot be followed without running it.")])
    }

    @Test("a line that is not an exact entry stops the read", arguments: [
        "false &&\nbrew(\"fixture-disabled\")",
        "true ||\nbrew(\"fixture-disabled\")",
        "false and\nbrew(\"fixture-disabled\")",
        "fixture.\nbrew(\"fixture-disabled\")",
        "values = 1,\nbrew(\"fixture-disabled\")",
        "true ? 1 :\nbrew(\"fixture-disabled\")",
        "if \"fixture\"\nbrew \"fixture-disabled\"\nend",
        "brew \"fixture-tool\" if false\nbrew \"fixture-disabled\"",
        "brew \"fixture-tool\"; exit\nbrew \"fixture-disabled\"",
        "brew \"fixture-tool\",\nbrew(\"fixture-disabled\")",
        "brew \"fixture-tool\", link:\nbrew(\"fixture-disabled\")",
        "brew \"fixture-tool\", link: true &&\nbrew(\"fixture-disabled\")",
    ])
    func anythingElseStopsTheRead(_ brewfile: String) {
        let items = BrewMDMBrewfile.parse(brewfile)
        #expect(items == [.skipped("Skipped everything from line 1: its Ruby cannot be followed without running it.")])
    }

    @Test("an entry may run over lines after a comma or inside brackets")
    func readsMultilineEntries() {
        let items = BrewMDMBrewfile.parse("""
        brew "fixture-tool", link: { overwrite: true }, # a reason

          args: [
            "HEAD",
          ]
        brew(
          "fixture-call",
          restart_service: :changed,
        )
        tap "fixture-org/tools", "https://example.invalid/tools.git", trusted: { casks: ["fixture-app"] }
        puts "done"
        brew "fixture-after"
        """)
        #expect(items == [
            .entry(.init(type: "brew", name: "fixture-tool", options: ["link", "args"])),
            .entry(.init(type: "brew", name: "fixture-call", options: ["restart_service"])),
            .entry(.init(type: "tap", name: "fixture-org/tools", options: ["trusted"])),
            .skipped("Skipped everything from line 11: its Ruby cannot be followed without running it."),
        ])
    }

    @Test("hash-rocket option keys are read like the short form")
    func readsHashRocketOptions() {
        let items = BrewMDMBrewfile.parse("""
        brew "fixture-tool", :args => ["HEAD"]
        brew "fixture-service", :restart_service => :changed, link: { overwrite: true }
        brew("fixture-call", :args=>["HEAD"])
        """)
        #expect(items == [
            .entry(.init(type: "brew", name: "fixture-tool", options: ["args"])),
            .entry(.init(type: "brew", name: "fixture-service", options: ["restart_service", "link"])),
            .entry(.init(type: "brew", name: "fixture-call", options: ["args"])),
        ])
    }

    @Test("a formula with options in any other form is not installed", arguments: [
        "brew \"fixture-tool\", \"args\": [\"HEAD\"]",
        "brew \"fixture-tool\", \"args\" => [\"HEAD\"]",
        "brew \"fixture-tool\", { :args => [\"HEAD\"] }",
        "brew \"fixture-tool\", **fixture_options",
        "brew \"fixture-tool\", fixture_options",
    ])
    func unsupportedOptionSyntaxIsRefused(_ brewfile: String) {
        #expect(BrewMDMBrewfile.parse(brewfile) == [.skipped("Skipped everything from line 1: its Ruby cannot be followed without running it.")])
    }

    @Test("a formula with build arguments is refused in either spelling")
    func refusesHashRocketBuildArguments() async throws {
        let brewfile = try BrewfileScratch("brew \"fixture-tool\", :args => [\"HEAD\"]\n")
        let client = BrewBundleClientFixture(
            outcomes: [.succeeded],
            reads: [["list", "--formula", "--full-name"]: ""]
        )

        let result = await BrewMDMLocalBrewCLI(client: client, environment: ["HOMEBREW_BUNDLE_NO_UPGRADE": "1"])
            .run(arguments: ["bundle", "--file=\(brewfile.path)"])

        #expect(result.exitStatus == EXIT_FAILURE)
        #expect(result.standardOutput.contains("Install options (args) are not available here."))
        #expect(await client.requests().isEmpty)
    }

    @Test("a formula brought current by an earlier upgrade is not upgraded again")
    func refreshesStateBetweenUpgrades() async throws {
        let brewfile = try BrewfileScratch("brew \"fixture-tool\"\nbrew \"fixture-lib\"\n")
        let client = RefreshingBundleClientFixture()

        let result = await BrewMDMLocalBrewCLI(client: client, environment: [:])
            .run(arguments: ["bundle", "--file=\(brewfile.path)"])

        #expect(result.exitStatus == EXIT_SUCCESS)
        #expect(result.standardOutput.contains("Using fixture-lib"))
        #expect(await client.requests() == [BrewMDMLocalHomebrewRequest(action: .upgrade, operand: "fixture-tool")].compactMap { $0 })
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

/// Both formulae are outdated until one upgrade runs, which brings both current.
private actor RefreshingBundleClientFixture: BrewMDMDaemonLocalHomebrewRequesting, BrewMDMDaemonLocalHomebrewReadRequesting {
    private var recorded: [BrewMDMLocalHomebrewRequest] = []

    func localHomebrew(_ request: BrewMDMLocalHomebrewRequest) async throws -> BrewMDMLocalHomebrewOutcome {
        recorded.append(request)
        return .succeeded
    }

    func localHomebrewRead(_ request: BrewMDMLocalHomebrewRead) async throws -> BrewMDMLocalHomebrewReadResult {
        let names = request.verb == .outdated && !recorded.isEmpty ? "" : "fixture-lib\nfixture-tool\n"
        return .answered(output: Data(names.utf8), exitStatus: 0)
    }

    func requests() -> [BrewMDMLocalHomebrewRequest] { recorded }
}
