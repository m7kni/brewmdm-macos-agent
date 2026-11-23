import BrewMDMBuild
import BrewMDMProtocol
import BrewMDMXPC
import CryptoKit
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
      "",
      "[applied policy]",
      "revision-id: \(revision)",
      "",
      "[versions]",
      "agent-version: \(safeValue(input.versions.agentVersion))",
      "cli-version: \(safeValue(input.versions.cliVersion))",
      "app-version: \(safeValue(input.versions.appVersion))",
      "daemon-version: \(safeValue(input.versions.daemonVersion))",
      "protocol-revision: \(safeValue(input.versions.protocolRevision))",
      "operating-system: \(safeValue(input.versions.operatingSystem))",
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
    logs: @Sendable () async -> (level: BrewMDMAppDiagnosticsLevel, text: String) =
      BrewMDMAppDiagnosticsLogCollector.collectFromDaemon,
    policyRevisionID: @Sendable () -> String? = BrewMDMAppPolicyRevisionReader.current,
    versions: BrewMDMDiagnosticsBundleVersions = .current()
  ) async -> String {
    let capture = await logs()
    return make(BrewMDMAppDiagnosticsBundleInput(
      status: status,
      snapshot: snapshot,
      connection: connection,
      isSnapshotStale: isSnapshotStale,
      diagnosticsLevel: capture.level,
      recentAgentLogs: capture.text,
      appliedPolicyRevisionID: policyRevisionID(),
      generatedAt: now(),
      versions: versions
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

  private static func safeValue(_ value: String) -> String {
    guard !value.isEmpty, value.utf8.count <= 256,
      value.unicodeScalars.allSatisfy({
        (0x20...0x7E).contains($0.value) && $0 != "\n" && $0 != "\r"
      })
    else { return "unavailable" }
    return value
  }
}

/// Asks the daemon status XPC for the bounded, redacted log excerpt and its diagnostics level. The
/// companion never launches a process or reads the service home for this: any failure is an empty
/// excerpt at the default level.
enum BrewMDMAppDiagnosticsLogCollector {
  static func collectFromDaemon() async -> (level: BrewMDMAppDiagnosticsLevel, text: String) {
    guard
      let configuration = try? BrewMDMAppLaunchConfiguration.make(
        signingInfo: BrewMDMSecuritySelfSigningInfoProvider()
      )
    else { return (.info, "") }
    return await collect(
      using: BrewMDMDaemonStatusClient(
        machServiceName: configuration.machServiceName,
        daemonIdentity: configuration.daemonIdentity
      )
    )
  }

  static func collect(
    using requester: any BrewMDMDaemonDiagnosticsLogRequesting
  ) async -> (level: BrewMDMAppDiagnosticsLevel, text: String) {
    guard let excerpt = try? await requester.diagnosticsLog() else { return (.info, "") }
    return (BrewMDMAppDiagnosticsLevel(rawValue: excerpt.level.rawValue) ?? .info, excerpt.text)
  }
}

enum BrewMDMAppPolicyRevisionReader {
  static func current() -> String? {
    guard let data = try? Data(
      contentsOf: URL(fileURLWithPath: "/private/var/db/brewmdm/policy-trust-state.v2")
    ), data.count >= 42, data.count <= 1_000_000 else { return nil }
    return revision(from: data)
  }

  static func revision(from data: Data) -> String? {
    let digestBytes = 32
    let outerMagic = Data("BMDMPTS2".utf8)
    let recordMagic = Data("BMDMPS02".utf8)
    let outerHeaderBytes = outerMagic.count + MemoryLayout<UInt32>.size
    guard data.count >= outerHeaderBytes + recordMagic.count + 2 + digestBytes,
      data.count <= 1_000_000
    else { return nil }

    let digestOffset = data.count - digestBytes
    let body = data.prefix(digestOffset)
    guard Data(SHA256.hash(data: body)) == data.suffix(digestBytes),
      body.prefix(outerMagic.count) == outerMagic
    else { return nil }

    let recordLength = UInt32(body[8]) << 24
      | UInt32(body[9]) << 16
      | UInt32(body[10]) << 8
      | UInt32(body[11])
    guard Int(recordLength) == body.count - outerHeaderBytes else { return nil }
    let recordStart = outerHeaderBytes
    let recordEnd = recordStart + Int(recordLength)
    let record = Data(body[recordStart..<recordEnd])
    guard record.count >= 10,
      record.prefix(recordMagic.count) == recordMagic,
      record[8] == 2,
      record[9] == 14
    else { return nil }

    var offset = 10
    var effectiveRevision: UInt64?
    for expectedTag in UInt8(1)...UInt8(14) {
      guard record.count - offset >= 5, record[offset] == expectedTag else { return nil }
      let length = UInt32(record[offset + 1]) << 24
        | UInt32(record[offset + 2]) << 16
        | UInt32(record[offset + 3]) << 8
        | UInt32(record[offset + 4])
      offset += 5
      guard Int(length) <= record.count - offset else { return nil }
      if expectedTag == 8, length == 8 {
        var value: UInt64 = 0
        for byte in record[offset..<(offset + Int(length))] {
          value = (value << 8) | UInt64(byte)
        }
        effectiveRevision = value
      }
      offset += Int(length)
    }
    guard offset == record.count else { return nil }
    return effectiveRevision.map { String($0) }
  }
}
