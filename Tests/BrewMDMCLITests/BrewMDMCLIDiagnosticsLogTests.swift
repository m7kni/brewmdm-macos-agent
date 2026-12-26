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

    @Test("Support exports admit version metadata only in its expected format")
    func privateVersionValues() {
        let versions = BrewMDMDiagnosticsBundleVersions(
            agentVersion: "/Users/example/tool", cliVersion: "0.3.0-wave67.test",
            appVersion: "internal.example.invalid", daemonVersion: "Bearer opaqueValue",
            protocolRevision: "private.example.invalid", operatingSystem: "Version 26.0 (Build 25A123)"
        )
        let text = BrewMDMDiagnosticsBundle(
            snapshot: nil, diagnosticsLevel: .info, recentAgentLogs: "", appliedPolicyRevisionID: nil,
            generatedAt: 1, versions: versions
        ).artifact
        #expect(!text.contains("example"))
        #expect(!text.contains("opaqueValue"))
        #expect(text.contains("cli-version: 0.3.0-wave67.test"))
        #expect(text.contains("operating-system: Version 26.0 (Build 25A123)"))
    }

    @Test("the revision, log section and level come from the daemon diagnostics reply")
    func bundleUsesDaemonExcerpt() async throws {
        let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
            level: .debug,
            text: "event=policy-converged\nevent=daemon-started protocol-revision=abc"
        )
        let client = DaemonClientFixture(.success(.init(log: excerpt, appliedPolicyRevision: 42, policyState: .active)))
        let result = await BrewMDMDiagnosticsBundleCLI(
            client: client,
            now: { 1_785_751_801 },
            versions: Self.versions
        ).run()

        #expect(result.exitStatus == 0)
        #expect(result.standardOutput.contains("diagnostics-level: debug"))
        #expect(result.standardOutput.contains("policy-state: active"))
        #expect(result.standardOutput.contains("server-reachability: not-tested"))
        #expect(result.standardOutput.contains("[applied policy]\nrevision-id: 42\n"))
        #expect(
            result.standardOutput.contains(
                "[recent agent logs]\nevent=policy-converged\nevent=daemon-started protocol-revision=abc\n"
            )
        )
        #expect(client.logRequests == 1)
    }

    @Test(
        "diagnostics export offers protected-file provisioning only for the split-origin cause during setup",
        arguments: [
            ("enrollment-split-origin-claim-not-found", BrewMDMDaemonStatusState.starting, true),
            ("enrollment-split-origin-claim-not-found", BrewMDMDaemonStatusState.failedClosed, true),
            ("enrollment-terminal", BrewMDMDaemonStatusState.starting, false),
            ("enrollment-split-origin-claim-not-found", BrewMDMDaemonStatusState.enrolled, false),
        ]
    )
    func splitOriginClaimGuidance(cause: String, state: BrewMDMDaemonStatusState, showsGuidance: Bool) async throws {
        let line = "event=enrollment-refused cause=\(cause)"
        let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(level: .info, text: line)
        let result = await BrewMDMDiagnosticsBundleCLI(
            client: DaemonClientFixture(.success(.init(log: excerpt)), state: state),
            now: { 1_785_751_801 },
            versions: Self.versions
        ).run()

        #expect(result.exitStatus == 0)
        #expect(result.standardOutput.contains("[recent agent logs]\n\(line)\n"))
        #expect(result.standardOutput.contains("an enrolment token") == showsGuidance)
        #expect(result.standardOutput.contains("protected file") == showsGuidance)
    }

    @Test("the CLI export preserves its v1 bytes including split-origin guidance")
    func cliExportBytes() async throws {
        let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
            level: .error,
            text: "event=enrollment-refused cause=enrollment-split-origin-claim-not-found"
        )
        let client = DaemonClientFixture(
            .success(.init(log: excerpt, appliedPolicyRevision: 42)), state: .failedClosed
        )
        let snapshot = try await client.status()
        let result = await BrewMDMDiagnosticsBundleCLI(
            client: client, now: { 1_785_751_801 }, versions: Self.versions
        ).run()

        let expected = """
            BrewMDM diagnostics bundle v1
            generated-at: 1785751801
            diagnostics-level: error

            [status snapshot]
            connection: connected
            state: failed-closed
            server-reachability: not-tested
            snapshot-stale: not-supplied
            build-variant: \(snapshot.buildVariant.rawValue)
            compliance: not-evaluated
            blocking-reason: not-supplied
            last-check-in-at: not-supplied
            active-operation-state: not-supplied
            recent-operation-state: not-supplied
            endpoint-log-stream-state: status-unavailable
            endpoint-log-stream-health: healthy
            endpoint-log-stream-last-acknowledged-sequence: 0

            [applied policy]
            revision-id: 42
            policy-state: not-supplied

            [versions]
            export-source: cli
            agent-version: 0.3.0-wave67.test
            cli-version: 0.3.0-wave67.test
            app-version: 0.3.0-wave67.test
            daemon-version: 0.3.0-wave67.test
            protocol-revision: unavailable
            operating-system: macOS 26.0

            [recent agent logs]
            event=enrollment-refused cause=enrollment-split-origin-claim-not-found

            [enrollment guidance]
            A recent interactive enrollment request returned 404 at the configured device origin, \
            which is separate from the browser approval origin. \
            If your deployment does not allow interactive enrollment on the device origin, ask your administrator \
            to give this Mac an enrolment token, in a protected file or a configuration profile, as the \
            Mode 1 integration kit describes. Otherwise, ask them to check the device origin and enrollment route.

            [excluded from this artifact]
            - enrollment codes and verification URLs
            - device, instance, operation, request and session identifiers
            - policy contents, package inventory and raw command output
            - administrator contact details and user names
            - credentials, tokens, private keys and environment variables
            - arbitrary filesystem paths and other personal data
            """ + "\n"
        #expect(result.exitStatus == 0)
        #expect(result.standardOutput.utf8.elementsEqual(expected.utf8))
    }

    @Test("policy revision stays display-only and bounded in the artifact", arguments: [
        (String(repeating: "1", count: 128), true),
        (String(repeating: "1", count: 129), false),
        ("", false),
        ("１２", false),
    ])
    func policyRevisionExportBoundary(revision: String, isAccepted: Bool) {
        let bundle = BrewMDMDiagnosticsBundle(
            snapshot: nil, diagnosticsLevel: .info, recentAgentLogs: "", appliedPolicyRevisionID: revision,
            generatedAt: 1, versions: Self.versions
        )
        let expected = isAccepted ? revision : "unavailable"
        #expect(bundle.artifact.contains("\nrevision-id: \(expected)\n"))
    }

    @Test("a daemon that cannot supply an excerpt leaves the section unavailable at the default level")
    func unavailableExcerpt() async throws {
        let unreachable = await BrewMDMDiagnosticsBundleCLI(
            client: DaemonClientFixture(.failure(DaemonFixtureError.unavailable)),
            now: { 1_785_751_801 },
            versions: Self.versions
        ).run()
        #expect(unreachable.exitStatus == 0)
        #expect(unreachable.standardOutput.contains("diagnostics-level: info"))
        #expect(unreachable.standardOutput.contains("[recent agent logs]\nunavailable\n"))
        #expect(unreachable.standardOutput.contains("[applied policy]\nrevision-id: unavailable\n"))

        let statusOnly = await BrewMDMDiagnosticsBundleCLI(
            client: StatusOnlyClientFixture(),
            now: { 1_785_751_801 },
            versions: Self.versions
        ).run()
        #expect(statusOnly.standardOutput.contains("diagnostics-level: info"))
        #expect(statusOnly.standardOutput.contains("[recent agent logs]\nunavailable\n"))
        #expect(statusOnly.standardOutput.contains("[applied policy]\nrevision-id: unavailable\n"))
    }

    @Test("a legacy daemon's excerpt remains usable without a revision")
    func legacyExcerptStillExports() async throws {
        let log = try BrewMDMDaemonDiagnosticsLogExcerpt(level: .debug, text: "event=policy-converged")
        let result = await BrewMDMDiagnosticsBundleCLI(
            client: DaemonClientFixture(.success(.init(log: log)))
        ).run()

        #expect(result.standardOutput.contains("[recent agent logs]\nevent=policy-converged\n"))
        #expect(result.standardOutput.contains("[applied policy]\nrevision-id: unavailable\n"))
    }

    @Test("the CLI sources launch no process and read no service home for diagnostics")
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
            #expect(!text.contains("policy-trust-state.v2"), "\(url.lastPathComponent) reads the policy trust record")
        }
        #expect(scanned > 0)
    }
}

private enum DaemonFixtureError: Error {
    case unavailable
}

final class DaemonClientFixture: BrewMDMDaemonStatusRequesting,
    BrewMDMDaemonDiagnosticsLogRequesting, @unchecked Sendable
{
    private let result: Result<BrewMDMDaemonDiagnostics, Error>
    private let lock = NSLock()
    private var requests = 0
    private let state: BrewMDMDaemonStatusState?

    init(_ result: Result<BrewMDMDaemonDiagnostics, Error>, state: BrewMDMDaemonStatusState? = nil) {
        self.result = result
        self.state = state
    }

    var logRequests: Int {
        lock.withLock { requests }
    }

    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        if let state { return BrewMDMDaemonStatusSnapshot(state: state) }
        return try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: nil
        )
    }

    func diagnostics() async throws -> BrewMDMDaemonDiagnostics {
        lock.withLock { requests += 1 }
        return try result.get()
    }

    func diagnosticsLog() async throws -> BrewMDMDaemonDiagnosticsLogExcerpt {
        guard let log = try await diagnostics().log else { throw BrewMDMDaemonStatusClientError.invalidReply }
        return log
    }
}

private struct StatusOnlyClientFixture: BrewMDMDaemonStatusRequesting {
    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        BrewMDMDaemonStatusSnapshot(state: .enrolled)
    }
}
