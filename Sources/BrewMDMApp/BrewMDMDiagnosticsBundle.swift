import BrewMDMBuild
import BrewMDMProtocol
import BrewMDMXPC
import CryptoKit
import Foundation

enum BrewMDMAppDiagnosticsLevel: String, Equatable, Sendable {
  case error
  case info
  case debug

  fileprivate var rank: Int {
    switch self {
    case .error: 0
    case .info: 1
    case .debug: 2
    }
  }

  fileprivate static func highest(_ values: [Self]) -> Self {
    values.max { $0.rank < $1.rank } ?? .info
  }
}

struct BrewMDMDiagnosticsBundleVersions: Equatable, Sendable {
  let agentVersion: String
  let cliVersion: String
  let appVersion: String
  let daemonVersion: String
  let protocolRevision: String
  let operatingSystem: String

  init(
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

  static func make(
    status: BrewMDMAppStatus,
    snapshot: BrewMDMDaemonStatusSnapshot?,
    connection: BrewMDMDaemonConnectionPresentation,
    isSnapshotStale: Bool,
    diagnosticsLevel: BrewMDMAppDiagnosticsLevel,
    recentAgentLogs: String,
    appliedPolicyRevisionID: String?,
    generatedAt: UInt64,
    versions: BrewMDMDiagnosticsBundleVersions
  ) -> String {
    let state: String = switch status {
    case .starting: "starting"
    case .awaitingApproval: "awaiting-approval"
    case .enrolled: "enrolled"
    case .notConverging: "enrolled-not-converging"
    case .failedClosed: "failed-closed"
    case .unavailable: "unavailable"
    }
    let logText = sanitizedLogText(recentAgentLogs)
    let revision = sanitizedRevision(appliedPolicyRevisionID)
    var lines = [
      "BrewMDM diagnostics bundle v1",
      "generated-at: \(generatedAt)",
      "diagnostics-level: \(diagnosticsLevel.rawValue)",
      "",
      "[status snapshot]",
      "connection: \(connection == .connected ? "connected" : "disconnected")",
      "state: \(state)",
      "snapshot-stale: \(isSnapshotStale)",
      "build-variant: \(snapshot?.buildVariant.rawValue ?? BrewMDMAgentBuild.variant.rawValue)",
      "compliance: \(snapshot?.compliance.rawValue ?? "not-supplied")",
      "blocking-reason: \(snapshot?.blockingReason?.rawValue ?? "not-supplied")",
      "last-check-in-at: \(snapshot?.lastCheckInAt.map(String.init) ?? "not-supplied")",
      "active-operation-state: \(snapshot?.activeOperation?.state.rawValue ?? "not-supplied")",
      "recent-operation-state: \(snapshot?.recentOperation?.state.rawValue ?? "not-supplied")",
      "endpoint-log-stream-state: \(snapshot?.endpointLogStream.state.rawValue ?? "not-supplied")",
      "endpoint-log-stream-health: \(snapshot?.endpointLogStream.deliveryHealth.rawValue ?? "not-supplied")",
      "endpoint-log-stream-last-acknowledged-sequence: \(snapshot?.endpointLogStream.lastAcknowledgedSequenceString ?? "not-supplied")",
      "",
      "[applied policy]",
      "revision-id: \(revision)",
      "",
      "[versions]",
      "agent-version: \(safeValue(versions.agentVersion))",
      "cli-version: \(safeValue(versions.cliVersion))",
      "app-version: \(safeValue(versions.appVersion))",
      "daemon-version: \(safeValue(versions.daemonVersion))",
      "protocol-revision: \(safeValue(versions.protocolRevision))",
      "operating-system: \(safeValue(versions.operatingSystem))",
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
    logs: @Sendable () -> (level: BrewMDMAppDiagnosticsLevel, text: String) =
      BrewMDMAppDiagnosticsLogCollector.collect,
    policyRevisionID: @Sendable () -> String? = BrewMDMAppPolicyRevisionReader.current,
    versions: BrewMDMDiagnosticsBundleVersions = .current()
  ) -> String {
    let capture = logs()
    return make(
      status: status,
      snapshot: snapshot,
      connection: connection,
      isSnapshotStale: isSnapshotStale,
      diagnosticsLevel: capture.level,
      recentAgentLogs: capture.text,
      appliedPolicyRevisionID: policyRevisionID(),
      generatedAt: now(),
      versions: versions
    )
  }

  static func sanitizedLogText(_ value: String) -> String {
    let lines = value.split(whereSeparator: \.isNewline).compactMap { line -> String? in
      guard let eventStart = line.range(of: "event=") else { return nil }
      var fields: [String] = []
      for token in line[eventStart.lowerBound...].split(whereSeparator: { $0 == " " || $0 == "\t" }) {
        let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { continue }
        let key = String(parts[0])
        let value = String(parts[1])
        guard allowedLogKeys.contains(key), validLogValue(key: key, value: value) else { continue }
        fields.append("\(key)=\(value)")
      }
      guard fields.first?.hasPrefix("event=") == true else { return nil }
      return fields.joined(separator: " ")
    }
    return lines.joined(separator: "\n")
  }

  private static let allowedLogKeys: Set<String> = [
    "event", "stage", "cause", "disposition", "digest", "lineage",
    "protocol-revision", "enrollment-origin", "key-provider", "policy-trust-roots",
    "gatekeeper", "metadata-reader", "package-identifier", "developer-team-identifier",
    "agent-version", "macos-version",
  ]

  private static let allowedEvents: Set<String> = [
    "daemon-started", "enrollment-attempt", "enrollment-challenge-presented", "session-established",
    "session-retry-scheduled", "enrollment-refused", "policy-reconciliation-attempt", "policy-converged",
    "policy-reconciliation-refused", "convergence-blocked", "inventory-collection-triggered",
    "inventory-collection-failed", "inventory-published", "inventory-publication-failed",
    "dependency-edges-publication-failed", "custom-attribute-publication-failed",
    "operation-offer-websocket-received", "operation-offer-long-poll-received", "operation-offer-long-poll-fallback",
    "operation-started", "operation-terminal", "catalogue-query-succeeded", "catalogue-query-failed",
    "catalogue-request-succeeded", "catalogue-request-failed", "self-install-request-succeeded",
    "self-install-request-failed", "containment-started", "containment-terminal", "root-helper-started",
    "root-helper-request-completed", "root-helper-request-refused", "device-identity-key-recovered",
    "endpoint-update-poll-failed", "endpoint-update-trust-lineage", "compiled-protocol-revision",
    "enrollment-identity-provider", "policy-trust-roots", "endpoint-update-assessor", "endpoint-update-target",
  ]

  private static func validLogValue(key: String, value: String) -> Bool {
    guard !value.isEmpty, value.utf8.count <= 256 else { return false }
    return switch key {
    case "event": allowedEvents.contains(value)
    default:
      value.unicodeScalars.allSatisfy {
        (0x30...0x39).contains($0.value)
          || (0x41...0x5A).contains($0.value)
          || (0x61...0x7A).contains($0.value)
          || "-._/".unicodeScalars.contains($0)
      }
    }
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

private enum BrewMDMAppDiagnosticsLogCollector {
  static func collect() -> (level: BrewMDMAppDiagnosticsLevel, text: String) {
    let level = currentLevel()
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/log")
    task.arguments = [
      "show", "--predicate",
      "subsystem == \"\(BrewMDMAgentBuild.variant.productIdentifierPrefix)\"",
      "--last", "24h", "--style", "compact",
    ] + (level == .debug ? ["--debug"] : level == .info ? ["--info"] : [])
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do {
      try task.run()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      task.waitUntilExit()
      guard task.terminationStatus == 0,
        let output = String(data: data.prefix(64 * 1024), encoding: .utf8)
      else { return (level, "") }
      return (level, output)
    } catch {
      return (level, "")
    }
  }

  private static func currentLevel() -> BrewMDMAppDiagnosticsLevel {
    guard let data = try? Data(
      contentsOf: URL(fileURLWithPath: "/private/var/db/brewmdm/diagnostics-levels.json")
    ),
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      root["schemaId"] as? String == "urn:brewmdm:protocol:agent-diagnostics-configuration:v1",
      (root["protocolVersion"] as? NSNumber)?.uint64Value == 1,
      let expiresAt = (root["expiresAt"] as? NSNumber)?.uint64Value,
      expiresAt > UInt64(max(0, Date().timeIntervalSince1970.rounded(.down))),
      let levels = root["levels"] as? [String: Any]
    else { return .info }
    let raw = ["daemon", "containment", "rootHelper"].compactMap { levels[$0] as? String }
    guard raw.count == 3 else { return .info }
    return .highest(raw.compactMap(BrewMDMAppDiagnosticsLevel.init(rawValue:)))
  }
}

private enum BrewMDMAppPolicyRevisionReader {
  static func current() -> String? {
    guard let data = try? Data(
      contentsOf: URL(fileURLWithPath: "/private/var/db/brewmdm/policy-trust-state.v2")
    ), data.count >= 42, data.count <= 1_000_000 else { return nil }
    let body = data.dropLast(32)
    guard Data(SHA256.hash(data: body)) == data.suffix(32),
      body.prefix(8) == Data("BMDMPTS2".utf8), body[8] == 2, body[9] == 14
    else { return nil }
    var offset = 10
    for expectedTag in UInt8(1)...UInt8(14) {
      guard body.count - offset >= 5, body[offset] == expectedTag else { return nil }
      let length = Int(UInt32(body[offset + 1]) << 24
        | UInt32(body[offset + 2]) << 16
        | UInt32(body[offset + 3]) << 8
        | UInt32(body[offset + 4]))
      offset += 5
      guard length <= body.count - offset else { return nil }
      if expectedTag == 8, length == 8 {
        var value: UInt64 = 0
        for byte in body[offset..<(offset + length)] {
          value = (value << 8) | UInt64(byte)
        }
        return String(value)
      }
      offset += length
    }
    return nil
  }
}
