import BrewMDMXPC
import Foundation

struct BrewMDMAppDiagnosticsBundleInput: Sendable {
  let status: BrewMDMAppStatus
  let snapshot: BrewMDMDaemonStatusSnapshot?
  let connection: BrewMDMDaemonConnectionPresentation
  let isSnapshotStale: Bool
  let diagnosticsLevel: BrewMDMDaemonDiagnosticsLevel
  let recentAgentLogs: String
  let appliedPolicyRevisionID: String?
  let generatedAt: UInt64
  let versions: BrewMDMDiagnosticsExportVersions
  var policyState: BrewMDMDaemonPolicyState?
}

/// Builds the one text artifact offered by the app. Only fixed, reviewed
/// status fields and sanitized agent events are admitted to the artifact.
enum BrewMDMAppDiagnosticsBundle {
  static let filename = BrewMDMDiagnosticsBundleFormat.filename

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
    let status = BrewMDMDiagnosticsBundleFormat.Status(
      snapshot: input.snapshot,
      connected: input.connection == .connected,
      state: state,
      isSnapshotStale: input.isSnapshotStale
    )
    return BrewMDMDiagnosticsBundleFormat(
      generatedAt: input.generatedAt,
      diagnosticsLevel: input.diagnosticsLevel,
      recentAgentLogs: input.recentAgentLogs,
      appliedPolicyRevisionID: input.appliedPolicyRevisionID,
      versions: input.versions,
      policyState: input.policyState
    ).render(source: .companion, status: status)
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
    versions: BrewMDMDiagnosticsExportVersions = .current(for: .companion)
  ) async -> String {
    let capture = await diagnostics()
    return make(BrewMDMAppDiagnosticsBundleInput(
      status: status,
      snapshot: snapshot,
      connection: connection,
      isSnapshotStale: isSnapshotStale,
      diagnosticsLevel: capture.log?.level ?? .info,
      recentAgentLogs: capture.log?.text ?? "",
      appliedPolicyRevisionID: capture.appliedPolicyRevision.map(String.init),
      generatedAt: now(),
      versions: versions,
      policyState: capture.policyState
    ))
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
