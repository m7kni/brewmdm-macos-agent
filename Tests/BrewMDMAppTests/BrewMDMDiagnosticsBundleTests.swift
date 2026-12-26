import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMApp

@Suite("companion diagnostics bundle log excerpt")
struct BrewMDMDiagnosticsBundleTests {
  private static let versions = BrewMDMDiagnosticsBundleVersions(
    agentVersion: "0.3.0-wave67.test",
    cliVersion: "0.3.0-wave67.test",
    appVersion: "0.3.0-wave67.test",
    daemonVersion: "0.3.0-wave67.test",
    protocolRevision: "protocol-test",
    operatingSystem: "macOS 26.0"
  )

  @Test("The bundle explains a deferred upgrade without identifying the package")
  func deferredUpgradeEvidence() throws {
    let item = try BrewMDMDaemonUpgradeDeferralSummary(
      presentationID: UUID(), targetKind: .cask, targetIdentity: "homebrew/cask/fixture-editor",
      targetVersion: "2.1.0", state: .deferredQuietHours, deadlineDisposition: .notReached,
      deadlineAt: 1_800_000_000, observedAt: 1_799_999_999
    )
    var snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
      lastCheckInAt: nil, compliance: .nonCompliant, complianceOutcome: .targetDenied,
      activeOperation: nil, recentOperation: nil,
      upgradeDeferrals: [item]
    )
    snapshot.daemonVersion = "0.3.64-wave.37"
    let text = BrewMDMAppDiagnosticsBundle.make(.init(
      status: .enrolled, snapshot: snapshot, connection: .connected, isSnapshotStale: false,
      diagnosticsLevel: .info, recentAgentLogs: "", appliedPolicyRevisionID: nil,
      generatedAt: 1_800_000_000, versions: Self.versions, policyState: .active
    ))
    #expect(text.contains("daemon-version: 0.3.64-wave.37"))
    #expect(text.contains("policy-state: active"))
    #expect(text.contains("compliance-outcome: target-denied"))
    #expect(text.contains("upgrade-state: deferred-quiet-hours"))
    #expect(!text.contains(item.targetIdentity))
    #expect(!text.contains(item.presentationID.uuidString))
  }

  @Test("the collector asks the daemon once and keeps its level and text")
  func collectorAsksTheDaemon() async throws {
    let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
      level: .debug,
      text: "event=policy-converged\nevent=daemon-started protocol-revision=abc"
    )
    let daemon = DiagnosticsRequesterFixture(.success(.init(log: excerpt)))

    let capture = await BrewMDMAppDiagnosticsCollector.collect(using: daemon)

    #expect(capture.log?.level == .debug)
    #expect(capture.log?.text == excerpt.text)
    #expect(capture.appliedPolicyRevision == nil)
    #expect(daemon.requests == 1)
  }

  @Test("an unreachable daemon yields an empty excerpt at the default level")
  func unreachableDaemon() async {
    let daemon = DiagnosticsRequesterFixture(.failure(BrewMDMDaemonStatusClientError.connectionUnavailable))

    let bundle = await export(using: daemon)

    #expect(bundle.contains("\ndiagnostics-level: info\n"))
    #expect(bundle.contains("\n[recent agent logs]\nunavailable\n"))
    #expect(bundle.contains("\n[applied policy]\nrevision-id: unavailable\n"))
    #expect(daemon.requests == 1)
  }

  @Test("the exported bundle carries the daemon's revision and excerpt in the unchanged layout")
  func bundleCarriesDaemonExcerpt() async throws {
    let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
      level: .debug,
      text: "event=policy-converged\nevent=daemon-started protocol-revision=abc"
    )
    let daemon = DiagnosticsRequesterFixture(.success(.init(log: excerpt, appliedPolicyRevision: 42)))

    let bundle = await export(using: daemon)

    #expect(bundle.hasPrefix("BrewMDM diagnostics bundle v1\ngenerated-at: 1785751801\ndiagnostics-level: debug\n"))
    #expect(bundle.contains("\n[applied policy]\nrevision-id: 42\n"))
    #expect(bundle.contains("\n[recent agent logs]\nevent=policy-converged\nevent=daemon-started protocol-revision=abc\n\n[excluded from this artifact]\n"))
    #expect(daemon.requests == 1)
  }

  @Test("the companion export preserves its v1 bytes when a failed setup snapshot is stale")
  func companionExportBytes() async throws {
    var snapshot = BrewMDMDaemonStatusSnapshot(state: .failedClosed)
    snapshot.daemonVersion = "1.2.3"
    let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
      level: .error,
      text: "event=enrollment-refused cause=enrollment-split-origin-claim-not-found"
    )
    let daemon = DiagnosticsRequesterFixture(.success(.init(log: excerpt, appliedPolicyRevision: 42)))
    let bundle = await BrewMDMAppDiagnosticsBundle.current(
      status: .unavailable,
      snapshot: snapshot,
      connection: .disconnected,
      isSnapshotStale: true,
      now: { 1_785_751_801 },
      diagnostics: { await BrewMDMAppDiagnosticsCollector.collect(using: daemon) },
      versions: Self.versions
    )

    let expected = """
      BrewMDM diagnostics bundle v1
      generated-at: 1785751801
      diagnostics-level: error

      [status snapshot]
      connection: disconnected
      state: unavailable
      server-reachability: not-tested
      snapshot-stale: true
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
      export-source: companion
      agent-version: 0.3.0-wave67.test
      cli-version: 0.3.0-wave67.test
      app-version: 0.3.0-wave67.test
      daemon-version: 1.2.3
      protocol-revision: unavailable
      operating-system: macOS 26.0

      [recent agent logs]
      event=enrollment-refused cause=enrollment-split-origin-claim-not-found

      [excluded from this artifact]
      - enrollment codes and verification URLs
      - device, instance, operation, request and session identifiers
      - policy contents, package inventory and raw command output
      - administrator contact details and user names
      - credentials, tokens, private keys and environment variables
      - arbitrary filesystem paths and other personal data
      """ + "\n"
    #expect(bundle.utf8.elementsEqual(expected.utf8))
  }

  private func export(using daemon: some BrewMDMDaemonDiagnosticsLogRequesting) async -> String {
    await BrewMDMAppDiagnosticsBundle.current(
      status: .enrolled,
      snapshot: nil,
      connection: .connected,
      isSnapshotStale: false,
      now: { 1_785_751_801 },
      diagnostics: { await BrewMDMAppDiagnosticsCollector.collect(using: daemon) },
      versions: Self.versions
    )
  }

  @Test("the companion sources launch no process and read no service home for diagnostics")
  func appSourcesLaunchNothing() throws {
    let sources = URL(filePath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/BrewMDMApp", isDirectory: true)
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

private final class DiagnosticsRequesterFixture: BrewMDMDaemonDiagnosticsLogRequesting,
  @unchecked Sendable
{
  private let result: Result<BrewMDMDaemonDiagnostics, Error>
  private let lock = NSLock()
  private var count = 0

  init(_ result: Result<BrewMDMDaemonDiagnostics, Error>) {
    self.result = result
  }

  var requests: Int {
    lock.withLock { count }
  }

  func diagnostics() async throws -> BrewMDMDaemonDiagnostics {
    lock.withLock { count += 1 }
    return try result.get()
  }

  func diagnosticsLog() async throws -> BrewMDMDaemonDiagnosticsLogExcerpt {
    guard let log = try await diagnostics().log else { throw BrewMDMDaemonStatusClientError.invalidReply }
    return log
  }
}
