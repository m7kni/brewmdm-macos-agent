import Foundation

/// The diagnostics floor the daemon applies, mirrored here so the companion app and the CLI never read
/// the service home themselves. The values are the agent diagnostics protocol's own vocabulary.
public enum BrewMDMDaemonDiagnosticsLevel: String, Equatable, Sendable, CaseIterable {
  case error
  case info
  case debug

  public var rank: Int {
    switch self {
    case .error: 0
    case .info: 1
    case .debug: 2
    }
  }

  public static func highest(_ values: [Self]) -> Self {
    values.max { $0.rank < $1.rank } ?? .info
  }
}

/// Hard bounds for the one read-only log excerpt the daemon status XPC may carry.
public enum BrewMDMDaemonDiagnosticsLogLimits {
  /// Largest raw log read and largest redacted excerpt, in UTF-8 bytes.
  public static let maximumExcerptUTF8Bytes = 64 * 1024
  /// Longest time the daemon lets the log read run before it is stopped.
  public static let maximumReadSeconds: TimeInterval = 10
  /// How far back the daemon looks.
  public static let lookbackHours = 24
}

/// Reduces unified-log text to the closed vocabulary the agent logger emits. Unified-log prefixes and any
/// unknown or malformed key and value are dropped, so a line never carries free text out of the daemon.
public enum BrewMDMDiagnosticsLogRedaction {
  public static func redacted(_ value: String) -> String {
    let lines = value.split(whereSeparator: \.isNewline).compactMap { line -> String? in
      guard let eventStart = line.range(of: "event=") else { return nil }
      var fields: [String] = []
      for token in line[eventStart.lowerBound...].split(whereSeparator: { $0 == " " || $0 == "\t" }) {
        let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { continue }
        let key = String(parts[0])
        let value = String(parts[1])
        guard allowedKeys.contains(key), validValue(key: key, value: value) else { continue }
        if key == "local-command", fields.first != "event=containment-terminal" { continue }
        fields.append("\(key)=\(value)")
      }
      guard fields.first?.hasPrefix("event=") == true else { return nil }
      return fields.joined(separator: " ")
    }
    return lines.joined(separator: "\n")
  }

  private static let allowedKeys: Set<String> = [
    "event", "stage", "cause", "disposition", "local-command", "digest", "lineage",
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

  private static func validValue(key: String, value: String) -> Bool {
    guard !value.isEmpty, value.utf8.count <= 256 else { return false }
    return switch key {
    case "event": allowedEvents.contains(value)
    case "local-command": BrewMDMLocalHomebrewAction(rawValue: value) != nil
    default:
      value.unicodeScalars.allSatisfy {
        (0x30...0x39).contains($0.value)
          || (0x41...0x5A).contains($0.value)
          || (0x61...0x7A).contains($0.value)
          || "-._/".unicodeScalars.contains($0)
      }
    }
  }
}

public enum BrewMDMDaemonDiagnosticsLogError: Error, Equatable, Sendable {
  case oversize
  case notRedacted
}

/// A bounded, already redacted excerpt of the agent's unified-log records, read by the daemon.
public struct BrewMDMDaemonDiagnosticsLogExcerpt: Equatable, Sendable {
  public let level: BrewMDMDaemonDiagnosticsLevel
  public let text: String

  /// Refuses text over the byte bound, and text that redaction would still change, so no caller can
  /// construct (or decode) an excerpt that carries anything outside the closed log vocabulary.
  public init(level: BrewMDMDaemonDiagnosticsLevel, text: String) throws {
    guard text.utf8.count <= BrewMDMDaemonDiagnosticsLogLimits.maximumExcerptUTF8Bytes else {
      throw BrewMDMDaemonDiagnosticsLogError.oversize
    }
    guard BrewMDMDiagnosticsLogRedaction.redacted(text) == text else {
      throw BrewMDMDaemonDiagnosticsLogError.notRedacted
    }
    self.level = level
    self.text = text
  }
}

/// Daemon side: produces the excerpt. It runs as the service account and never as root.
public protocol BrewMDMDaemonDiagnosticsLogProviding: Sendable {
  func diagnosticsLog() -> BrewMDMDaemonDiagnosticsLogExcerpt?
}

/// The opt-in status data used by diagnostics exporters. Neither field conveys policy authority.
public struct BrewMDMDaemonDiagnostics: Equatable, Sendable {
  public let log: BrewMDMDaemonDiagnosticsLogExcerpt?
  /// The persisted effective revision, if available, independent of log availability.
  public let appliedPolicyRevision: UInt64?

  public init(
    log: BrewMDMDaemonDiagnosticsLogExcerpt? = nil,
    appliedPolicyRevision: UInt64? = nil
  ) {
    self.log = log
    self.appliedPolicyRevision = appliedPolicyRevision
  }
}

/// Client side: asks the daemon status XPC instead of reading the service home or logs itself.
public protocol BrewMDMDaemonDiagnosticsLogRequesting: Sendable {
  func diagnosticsLog() async throws -> BrewMDMDaemonDiagnosticsLogExcerpt
  func diagnostics() async throws -> BrewMDMDaemonDiagnostics
}

public extension BrewMDMDaemonDiagnosticsLogRequesting {
  /// A log-only client can still provide its excerpt without claiming a policy revision.
  func diagnostics() async throws -> BrewMDMDaemonDiagnostics {
    .init(log: try await diagnosticsLog())
  }
}

public enum BrewMDMDaemonDiagnosticsLogReplyValidator {
  public static func validate(
    _ reply: BrewMDMDaemonStatusReply,
    for requestIdentifier: UUID
  ) throws -> BrewMDMDaemonDiagnosticsLogExcerpt {
    guard reply.requestIdentifier == requestIdentifier else {
      throw BrewMDMDaemonStatusClientError.replyMismatch
    }
    guard let excerpt = reply.diagnosticsLog else {
      throw BrewMDMDaemonStatusClientError.invalidReply
    }
    return excerpt
  }
}
