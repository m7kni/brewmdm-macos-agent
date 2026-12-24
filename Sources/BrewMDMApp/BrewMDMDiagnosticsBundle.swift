import BrewMDMBuild
import BrewMDMXPC
import Foundation

enum BrewMDMAppDiagnosticsLevel: String, Equatable, Sendable {
  case error
  case info
  case debug
}

struct BrewMDMDiagnosticsBundleVersions: Equatable, Sendable {
  let agentVersion: String
  let cliVersion: String
  let appVersion: String
  let daemonVersion: String
  let protocolRevision: String
  let operatingSystem: String

  static func current() -> Self {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      ?? "unavailable"
    return Self(
      agentVersion: "not-supplied",
      cliVersion: "not-supplied",
      appVersion: version,
      daemonVersion: "not-supplied",
      protocolRevision: BrewMDMAgentBuild.compiledProtocolRevision,
      operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString
    )
  }
}

struct BrewMDMAppDiagnosticsBundleInput: Sendable {
  let status: BrewMDMAppStatus
  let snapshot: BrewMDMDaemonStatusSnapshot?
  let connection: BrewMDMDaemonConnectionPresentation
  let isSnapshotStale: Bool
  let diagnosticsLevel: BrewMDMAppDiagnosticsLevel
  let recentAgentLogs: String
  let appliedPolicyRevisionID: String?
  let generatedAt: UInt64
  let versions: BrewMDMDiagnosticsBundleVersions
  var policyState: BrewMDMDaemonPolicyState?
}

/// Builds the one text artifact offered by the app. Only fixed, reviewed
/// status fields and sanitized agent events are admitted to the artifact.
enum BrewMDMAppDiagnosticsBundle {
  static let filename = "brewmdm-diagnostics.txt"
  static let exclusionList = [
    "enrollment codes and verification URLs",
    "device, instance, operation, request and session identifiers",
    "policy contents, package inventory and raw command output",
    "administrator contact details and user names",
    "credentials, tokens, private keys and environment variables",
    "arbitrary filesystem paths and other personal data",
  ]

  static func make(_ input: BrewMDMAppDiagnosticsBundleInput) -> String {
    let state: String = switch input.status {
    case .starting: "starting"
    case .notConfigured: "not-configured"
    case .awaitingApproval: "awaiting-approval"
    case .enrolled: "enrolled"
    case .notConverging: "enrolled-not-converging"
    case .failedClosed: "failed-closed"
    case .unavailable: "unavailable"
    }
    let logText = sanitizedLogText(input.recentAgentLogs)
    let revision = sanitizedRevision(input.appliedPolicyRevisionID)
    var lines = [
      "BrewMDM diagnostics bundle v1",
      "generated-at: \(input.generatedAt)",
      "diagnostics-level: \(input.diagnosticsLevel.rawValue)",
      "",
      "[status snapshot]",
      "connection: \(input.connection == .connected ? "connected" : "disconnected")",
      "state: \(state)",
      "server-reachability: not-tested",
      "snapshot-stale: \(input.isSnapshotStale)",
      "build-variant: \(input.snapshot?.buildVariant.rawValue ?? BrewMDMAgentBuild.variant.rawValue)",
      "compliance: \(input.snapshot?.compliance.rawValue ?? "not-supplied")",
      "blocking-reason: \(input.snapshot?.blockingReason?.rawValue ?? "not-supplied")",
      "last-check-in-at: \(input.snapshot?.lastCheckInAt.map(String.init) ?? "not-supplied")",
      "active-operation-state: \(input.snapshot?.activeOperation?.state.rawValue ?? "not-supplied")",
      "recent-operation-state: \(input.snapshot?.recentOperation?.state.rawValue ?? "not-supplied")",
      "endpoint-log-stream-state: \(input.snapshot?.endpointLogStream.state.rawValue ?? "not-supplied")",
      "endpoint-log-stream-health: \(input.snapshot?.endpointLogStream.deliveryHealth.rawValue ?? "not-supplied")",
      "endpoint-log-stream-last-acknowledged-sequence: \(input.snapshot?.endpointLogStream.lastAcknowledgedSequenceString ?? "not-supplied")",
    ] + BrewMDMDiagnosticMetadata.statusLines(input.snapshot) + [
      "",
      "[applied policy]",
      "revision-id: \(revision)",
      "policy-state: \(input.policyState?.rawValue ?? "not-supplied")",
      "",
      "[versions]",
      "export-source: companion",
      "agent-version: \(BrewMDMDiagnosticMetadata.version(input.versions.agentVersion))",
      "cli-version: \(BrewMDMDiagnosticMetadata.version(input.versions.cliVersion))",
      "app-version: \(BrewMDMDiagnosticMetadata.version(input.versions.appVersion))",
      "daemon-version: \(BrewMDMDiagnosticMetadata.version(input.snapshot?.daemonVersion ?? input.versions.daemonVersion))",
      "protocol-revision: \(BrewMDMDiagnosticMetadata.revision(input.versions.protocolRevision))",
      "operating-system: \(BrewMDMDiagnosticMetadata.operatingSystem(input.versions.operatingSystem))",
      "",
      "[recent agent logs]",
      logText.isEmpty ? "unavailable" : logText,
      "",
      "[excluded from this artifact]",
    ]
    lines.append(contentsOf: exclusionList.map { "- \($0)" })
    return lines.joined(separator: "\n") + "\n"
  }

  static func current(
    status: BrewMDMAppStatus,
    snapshot: BrewMDMDaemonStatusSnapshot?,
    connection: BrewMDMDaemonConnectionPresentation,
    isSnapshotStale: Bool,
    now: @Sendable () -> UInt64 = {
      UInt64(max(0, Date().timeIntervalSince1970.rounded(.down)))
    },
    diagnostics: @Sendable () async -> BrewMDMDaemonDiagnostics =
      BrewMDMAppDiagnosticsCollector.collectFromDaemon,
    versions: BrewMDMDiagnosticsBundleVersions = .current()
  ) async -> String {
    let capture = await diagnostics()
    let level = capture.log.flatMap { BrewMDMAppDiagnosticsLevel(rawValue: $0.level.rawValue) }
    return make(BrewMDMAppDiagnosticsBundleInput(
      status: status,
      snapshot: snapshot,
      connection: connection,
      isSnapshotStale: isSnapshotStale,
      diagnosticsLevel: level ?? .info,
      recentAgentLogs: capture.log?.text ?? "",
      appliedPolicyRevisionID: capture.appliedPolicyRevision.map(String.init),
      generatedAt: now(),
      versions: versions,
      policyState: capture.policyState
    ))
  }

  /// Keeps only the closed log vocabulary emitted by the agent logger. The daemon already redacts the
  /// excerpt it sends; the bundle applies the same rule again before anything reaches the artifact.
  static func sanitizedLogText(_ value: String) -> String {
    BrewMDMDiagnosticsLogRedaction.redacted(value)
  }

  private static func sanitizedRevision(_ value: String?) -> String {
    guard let value, !value.isEmpty, value.utf8.count <= 128,
      value.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) })
    else { return "unavailable" }
    return value
  }
}

/// Asks the existing daemon status XPC for the bounded excerpt and display-only revision.
enum BrewMDMAppDiagnosticsCollector {
  static func collectFromDaemon() async -> BrewMDMDaemonDiagnostics {
    guard
      let configuration = try? BrewMDMAppLaunchConfiguration.make(
        signingInfo: BrewMDMSecuritySelfSigningInfoProvider()
      )
    else { return .init() }
    return await collect(
      using: BrewMDMDaemonStatusClient(
        machServiceName: configuration.machServiceName,
        daemonIdentity: configuration.daemonIdentity
      )
    )
  }

  static func collect(
    using requester: any BrewMDMDaemonDiagnosticsLogRequesting
  ) async -> BrewMDMDaemonDiagnostics {
    (try? await requester.diagnostics()) ?? .init()
  }
}
