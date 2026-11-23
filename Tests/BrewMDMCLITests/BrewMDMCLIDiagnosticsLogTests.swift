import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMCLI

@Suite("CLI diagnostics bundle log excerpt")
struct BrewMDMCLIDiagnosticsLogTests {
    private static let versions = BrewMDMDiagnosticsBundleVersions(
        agentVersion: "0.3.0-wave67.test",
        cliVersion: "0.3.0-wave67.test",
        appVersion: "0.3.0-wave67.test",
        daemonVersion: "0.3.0-wave67.test",
        protocolRevision: "protocol-test",
        operatingSystem: "macOS 26.0"
    )

    @Test("the log section and level come from the daemon excerpt")
    func bundleUsesDaemonExcerpt() async throws {
        let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
            level: .debug,
            text: "event=policy-converged\nevent=daemon-started protocol-revision=abc"
        )
        let client = DaemonClientFixture(excerpt: .success(excerpt))
        let result = await BrewMDMDiagnosticsBundleCLI(
            client: client,
            policyRevisionID: { "42" },
            now: { 1_785_751_801 },
            versions: Self.versions
        ).run()

        #expect(result.exitStatus == 0)
        #expect(result.standardOutput.contains("diagnostics-level: debug"))
        #expect(
            result.standardOutput.contains(
                "[recent agent logs]\nevent=policy-converged\nevent=daemon-started protocol-revision=abc\n"
            )
        )
        #expect(client.logRequests == 1)
    }

    @Test("a daemon that cannot supply an excerpt leaves the section unavailable at the default level")
    func unavailableExcerpt() async throws {
        let unreachable = await BrewMDMDiagnosticsBundleCLI(
            client: DaemonClientFixture(excerpt: .failure(DaemonFixtureError.unavailable)),
            policyRevisionID: { nil },
            now: { 1_785_751_801 },
            versions: Self.versions
        ).run()
        #expect(unreachable.exitStatus == 0)
        #expect(unreachable.standardOutput.contains("diagnostics-level: info"))
        #expect(unreachable.standardOutput.contains("[recent agent logs]\nunavailable\n"))

        let statusOnly = await BrewMDMDiagnosticsBundleCLI(
            client: StatusOnlyClientFixture(),
            policyRevisionID: { nil },
            now: { 1_785_751_801 },
            versions: Self.versions
        ).run()
        #expect(statusOnly.standardOutput.contains("diagnostics-level: info"))
        #expect(statusOnly.standardOutput.contains("[recent agent logs]\nunavailable\n"))
    }

    @Test("the CLI sources launch no process and read no log or level file themselves")
    func cliSourcesLaunchNothing() throws {
        let sources = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BrewMDMCLI", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            scanned += 1
            #expect(!text.contains("/usr/bin/log"), "\(url.lastPathComponent) names the log reader")
            #expect(!text.contains("Process()"), "\(url.lastPathComponent) launches a process")
            #expect(!text.contains("diagnostics-levels.json"), "\(url.lastPathComponent) reads the level file")
        }
        #expect(scanned > 0)
    }
}

private enum DaemonFixtureError: Error {
    case unavailable
}

private final class DaemonClientFixture: BrewMDMDaemonStatusRequesting,
    BrewMDMDaemonDiagnosticsLogRequesting, @unchecked Sendable
{
    private let excerpt: Result<BrewMDMDaemonDiagnosticsLogExcerpt, Error>
    private let lock = NSLock()
    private var requests = 0

    init(excerpt: Result<BrewMDMDaemonDiagnosticsLogExcerpt, Error>) {
        self.excerpt = excerpt
    }

    var logRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: nil
        )
    }

    func diagnosticsLog() async throws -> BrewMDMDaemonDiagnosticsLogExcerpt {
        lock.lock()
        requests += 1
        lock.unlock()
        return try excerpt.get()
    }
}

private struct StatusOnlyClientFixture: BrewMDMDaemonStatusRequesting {
    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        BrewMDMDaemonStatusSnapshot(state: .enrolled)
    }
}
