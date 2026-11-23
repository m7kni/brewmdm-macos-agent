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

  @Test("the collector asks the daemon once and keeps its level and text")
  func collectorAsksTheDaemon() async throws {
    let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
      level: .debug,
      text: "event=policy-converged\nevent=daemon-started protocol-revision=abc"
    )
    let daemon = DiagnosticsLogRequesterFixture(.success(excerpt))

    let capture = await BrewMDMAppDiagnosticsLogCollector.collect(using: daemon)

    #expect(capture.level == .debug)
    #expect(capture.text == excerpt.text)
    #expect(daemon.requests == 1)
  }

  @Test("an unreachable daemon yields an empty excerpt at the default level")
  func unreachableDaemon() async {
    let daemon = DiagnosticsLogRequesterFixture(.failure(BrewMDMDaemonStatusClientError.connectionUnavailable))

    let capture = await BrewMDMAppDiagnosticsLogCollector.collect(using: daemon)

    #expect(capture.level == .info)
    #expect(capture.text.isEmpty)
    #expect(daemon.requests == 1)
  }

  @Test("the exported bundle carries the daemon's level and excerpt in the unchanged layout")
  func bundleCarriesDaemonExcerpt() async throws {
    let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
      level: .debug,
      text: "event=policy-converged\nevent=daemon-started protocol-revision=abc"
    )
    let daemon = DiagnosticsLogRequesterFixture(.success(excerpt))

    let bundle = await BrewMDMAppDiagnosticsBundle.current(
      status: .enrolled,
      snapshot: nil,
      connection: .connected,
      isSnapshotStale: false,
      now: { 1_785_751_801 },
      logs: { await BrewMDMAppDiagnosticsLogCollector.collect(using: daemon) },
      policyRevisionID: { "42" },
      versions: Self.versions
    )

    #expect(bundle.hasPrefix("BrewMDM diagnostics bundle v1\ngenerated-at: 1785751801\ndiagnostics-level: debug\n"))
    #expect(bundle.contains("\n[recent agent logs]\nevent=policy-converged\nevent=daemon-started protocol-revision=abc\n\n[excluded from this artifact]\n"))
    #expect(daemon.requests == 1)
  }

  @Test("the companion sources launch no process and read no log or level file themselves")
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
    }
    #expect(scanned > 0)
  }
}

private final class DiagnosticsLogRequesterFixture: BrewMDMDaemonDiagnosticsLogRequesting,
  @unchecked Sendable
{
  private let result: Result<BrewMDMDaemonDiagnosticsLogExcerpt, Error>
  private let lock = NSLock()
  private var count = 0

  init(_ result: Result<BrewMDMDaemonDiagnosticsLogExcerpt, Error>) {
    self.result = result
  }

  var requests: Int {
    lock.lock()
    defer { lock.unlock() }
    return count
  }

  func diagnosticsLog() async throws -> BrewMDMDaemonDiagnosticsLogExcerpt {
    lock.lock()
    count += 1
    lock.unlock()
    return try result.get()
  }
}
