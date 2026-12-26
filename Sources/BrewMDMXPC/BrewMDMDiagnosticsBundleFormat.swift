import BrewMDMBuild
import Foundation

/// Version inputs for a diagnostic export. The renderer admits only recognised version formats.
public struct BrewMDMDiagnosticsExportVersions: Equatable, Sendable {
  public let agentVersion: String
  public let cliVersion: String
  public let appVersion: String
  public let daemonVersion: String
  public let protocolRevision: String
  public let operatingSystem: String

  public init(
    agentVersion: String,
    cliVersion: String,
    appVersion: String,
    daemonVersion: String,
    protocolRevision: String,
    operatingSystem: String
  ) {
    self.agentVersion = agentVersion
    self.cliVersion = cliVersion
    self.appVersion = appVersion
    self.daemonVersion = daemonVersion
    self.protocolRevision = protocolRevision
    self.operatingSystem = operatingSystem
  }

  /// Supplies the CLI's local version metadata. Daemon metadata comes from the status snapshot.
  public static func current() -> Self { current(for: .cli) }

  package static func current(for source: BrewMDMDiagnosticsBundleFormat.Source) -> Self {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      ?? "unavailable"
    return Self(
      agentVersion: "not-supplied",
      cliVersion: source == .cli ? version : "not-supplied",
      appVersion: source == .companion ? version : "not-supplied",
      daemonVersion: "not-supplied",
      protocolRevision: BrewMDMAgentBuild.compiledProtocolRevision,
      operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString
    )
  }
}

/// Renders the v1 support artifact from reviewed fields, without collecting any daemon data.
package struct BrewMDMDiagnosticsBundleFormat: Equatable, Sendable {
  package enum Source: String {
    case cli
    case companion
  }

  /// Each caller chooses the presented state, connection and freshness. Only the exportable
  /// projection is retained, not the snapshot's private fields.
  package struct Status: Equatable, Sendable {
    let lines: [String]
    let reportedDaemonVersion: String?

    package init(
      snapshot: BrewMDMDaemonStatusSnapshot?, connected: Bool, state: String, isSnapshotStale: Bool?
    ) {
      lines = [
        "connection: \(connected ? "connected" : "disconnected")",
        "state: \(state)",
        "server-reachability: not-tested",
        "snapshot-stale: \(isSnapshotStale.map { String($0) } ?? "not-supplied")",
        "build-variant: \(snapshot?.buildVariant.rawValue ?? BrewMDMAgentBuild.variant.rawValue)",
        "compliance: \(snapshot?.compliance.rawValue ?? "not-supplied")",
        "blocking-reason: \(snapshot?.blockingReason?.rawValue ?? "not-supplied")",
        "last-check-in-at: \(snapshot?.lastCheckInAt.map(String.init) ?? "not-supplied")",
        "active-operation-state: \(snapshot?.activeOperation?.state.rawValue ?? "not-supplied")",
        "recent-operation-state: \(snapshot?.recentOperation?.state.rawValue ?? "not-supplied")",
        "endpoint-log-stream-state: \(snapshot?.endpointLogStream.state.rawValue ?? "not-supplied")",
        "endpoint-log-stream-health: \(snapshot?.endpointLogStream.deliveryHealth.rawValue ?? "not-supplied")",
        "endpoint-log-stream-last-acknowledged-sequence: \(snapshot?.endpointLogStream.lastAcknowledgedSequenceString ?? "not-supplied")",
      ] + BrewMDMDiagnosticMetadata.statusLines(snapshot)
      reportedDaemonVersion = snapshot?.daemonVersion
    }
  }

  package static let filename = "brewmdm-diagnostics.txt"
  package static let exclusionList = [
    "enrollment codes and verification URLs",
    "device, instance, operation, request and session identifiers",
    "policy contents, package inventory and raw command output",
    "administrator contact details and user names",
    "credentials, tokens, private keys and environment variables",
    "arbitrary filesystem paths and other personal data",
  ]

  package let generatedAt: UInt64
  package let diagnosticsLevel: BrewMDMDaemonDiagnosticsLevel
  package let recentAgentLogs: String
  package let appliedPolicyRevisionID: String
  package let versions: BrewMDMDiagnosticsExportVersions
  private let policyState: BrewMDMDaemonPolicyState?

  package init(
    generatedAt: UInt64,
    diagnosticsLevel: BrewMDMDaemonDiagnosticsLevel,
    recentAgentLogs: String,
    appliedPolicyRevisionID: String?,
    versions: BrewMDMDiagnosticsExportVersions,
    policyState: BrewMDMDaemonPolicyState? = nil
  ) {
    self.generatedAt = generatedAt
    self.diagnosticsLevel = diagnosticsLevel
    // Apply the daemon's closed vocabulary again before anything reaches the artifact.
    self.recentAgentLogs = BrewMDMDiagnosticsLogRedaction.redacted(recentAgentLogs)
    self.appliedPolicyRevisionID = Self.sanitizedRevision(appliedPolicyRevisionID)
    self.versions = versions
    self.policyState = policyState
  }

  package func render(source: Source, status: Status, enrollmentGuidance: String? = nil) -> String {
    var lines = [
      "BrewMDM diagnostics bundle v1",
      "generated-at: \(generatedAt)",
      "diagnostics-level: \(diagnosticsLevel.rawValue)",
      "",
      "[status snapshot]",
    ]
    lines.append(contentsOf: status.lines)
    lines += [
      "",
      "[applied policy]",
      "revision-id: \(appliedPolicyRevisionID)",
      "policy-state: \(policyState?.rawValue ?? "not-supplied")",
      "",
      "[versions]",
      "export-source: \(source.rawValue)",
      "agent-version: \(BrewMDMDiagnosticMetadata.version(versions.agentVersion))",
      "cli-version: \(BrewMDMDiagnosticMetadata.version(versions.cliVersion))",
      "app-version: \(BrewMDMDiagnosticMetadata.version(versions.appVersion))",
      "daemon-version: \(BrewMDMDiagnosticMetadata.version(status.reportedDaemonVersion ?? versions.daemonVersion))",
      "protocol-revision: \(BrewMDMDiagnosticMetadata.revision(versions.protocolRevision))",
      "operating-system: \(BrewMDMDiagnosticMetadata.operatingSystem(versions.operatingSystem))",
      "",
      "[recent agent logs]",
      recentAgentLogs.isEmpty ? "unavailable" : recentAgentLogs,
    ]
    if let enrollmentGuidance { lines += ["", "[enrollment guidance]", enrollmentGuidance] }
    lines += ["", "[excluded from this artifact]"]
    lines.append(contentsOf: Self.exclusionList.map { "- \($0)" })
    return lines.joined(separator: "\n") + "\n"
  }

  private static func sanitizedRevision(_ value: String?) -> String {
    guard let value, !value.isEmpty, value.utf8.count <= 128,
      value.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) })
    else { return "unavailable" }
    return value
  }
}
