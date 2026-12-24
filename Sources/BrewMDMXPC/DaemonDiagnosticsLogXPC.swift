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
        guard validValue(key: key, value: value) else { continue }
        if key == "local-command", fields.first != "event=containment-terminal" { continue }
        fields.append("\(key)=\(value)")
      }
      guard fields.first?.hasPrefix("event=") == true else { return nil }
      return fields.joined(separator: " ")
    }
    return lines.joined(separator: "\n")
  }

  private static let allowedEvents: Set<String> = [
    "daemon-started", "enrollment-attempt", "enrollment-challenge-presented", "session-established",
    "session-retry-scheduled", "enrollment-refused", "policy-reconciliation-attempt", "policy-converged",
    "policy-reconciliation-refused", "convergence-blocked", "inventory-collection-triggered",
    "inventory-collection-failed", "inventory-published", "inventory-publication-failed",
    "dependency-edges-publication-failed", "custom-attribute-publication-failed",
    "operation-offer-websocket-received", "operation-offer-long-poll-received", "operation-offer-long-poll-fallback",
    "operation-started", "operation-terminal", "operation-recovery-refused", "catalogue-query-succeeded", "catalogue-query-failed",
    "catalogue-request-succeeded", "catalogue-request-failed", "self-install-request-succeeded",
    "self-install-request-failed", "containment-started", "containment-terminal", "root-helper-started",
    "root-helper-request-completed", "root-helper-request-refused", "device-identity-key-recovered",
    "endpoint-update-poll-failed", "endpoint-update-trust-lineage", "compiled-protocol-revision",
    "enrollment-identity-provider", "policy-trust-roots", "endpoint-update-assessor", "endpoint-update-target",
  ]

  // Export only reviewed logger values. In particular a sanitised free-form
  // inventory diagnostic is still free text and does not belong in a bundle.
  private static let stages: Set<String> = [
    "receipt-drain", "terminal-reconcile", "session", "resolve", "staging", "staged-read",
    "receipt-read", "admission", "download", "assessment", "stage-write", "acknowledgement",
    "rollback-authorization", "device-identity", "device-sign",
  ]

  private static let causes: Set<String> = [
    "concurrent-run", "unsupported-recovery-version", "binding-conflict", "key-unavailable",
    "enrollment-failed", "enrollment-invalid-input", "enrollment-terminal",
    "enrollment-split-origin-claim-not-found", "enrollment-retryable-preapproval",
    "enrollment-retryable-completion", "enrollment-name-conflict-retire-existing-endpoint",
    "enrollment-preapproval-outcome-unknown", "enrollment-concurrent-action", "session-unavailable",
    "session-transient", "session-persistent", "session-terminal", "unavailable", "cancelled",
    "policy-trust-unavailable", "policy-authority-changed", "no-policy-assigned", "state-unavailable",
    "response-rejected", "invalid-report", "invalid-dependency-report",
    "dependency-package-limit-exceeded", "dependency-command-failed", "invalid-dependency-output",
    "dependency-collection-failed", "terminal",
    "invalid-catalogue-formula-identities", "inventory-command-failed",
    "formula-metadata-command-failed", "outdated-command-failed", "version-command-failed",
    "invalid-inventory-source", "invalid-version-output", "invalid-snapshot", "denied", "conflict",
    "rate-limited", "transport-failure", "invalid-response", "resolve-content-type",
    "resolve-content-encoding", "resolve-cache-control", "resolve-wire-contract", "invalid-request",
    "invalid-origin", "request-too-large", "response-too-large", "custody-unavailable",
    "signing-failed", "device-identity-acl-refused", "persistence", "manifest-rejected",
    "manifest-expired", "rollback-floor", "package-rejected", "assessment-rejected",
    "staged-package-conflict", "receipt-conflict", "rollback-source-absent",
    "invalid-manifest-identifier", "manifest-undecodable", "trust-root-unknown", "signature-mismatch",
    "package-identifier-mismatch", "developer-team-mismatch", "agent-version-out-of-range",
    "macos-version-out-of-range", "rollback-directive-mismatch", "unclassified",
  ]

  private static let dispositions: Set<String> = [
    "succeeded", "failed", "cancelled", "expired", "denied", "completed", "prelaunch-failed",
    "post-start-failed", "report-pending", "result-pending", "target-denied", "predicted-member-denied",
    "executed-contained", "executed-with-admitted-divergence", "policy-unavailable-or-corrupt",
    "prediction-unavailable-or-ambiguous", "pre-state-changed", "execution-failed-contained",
    "containment-breach", "containment-unknown", "available", "state-unavailable",
    "required-cask-install-unavailable", "operation-failed-closed",
  ]

  private static func validValue(key: String, value: String) -> Bool {
    guard !value.isEmpty, value.utf8.count <= 256 else { return false }
    return switch key {
    case "event": allowedEvents.contains(value)
    case "local-command": BrewMDMLocalHomebrewAction(rawValue: value) != nil
    case "stage": stages.contains(value)
    case "cause": causes.contains(value) || value.wholeMatch(of: #/http-[1-5][0-9]{2}/#) != nil
    case "disposition": dispositions.contains(value)
    case "lineage": value == "test-only" || value == "production"
    case "protocol-revision": BrewMDMDiagnosticMetadata.isRevision(value)
    case "enrollment-origin": value == "managed-configuration"
    case "key-provider": value == "root-helper"
    case "policy-trust-roots": value == "pinned-policy-root"
    case "gatekeeper": value == "darwin-security-assessment"
    case "metadata-reader": value == "xar"
    case "agent-version": BrewMDMDiagnosticMetadata.isVersion(value)
    case "macos-version": value.wholeMatch(of: #/[0-9]+(\.[0-9]+){1,2}/#) != nil
    default: false
    }
  }
}

package enum BrewMDMDiagnosticMetadata {
  static func isRevision(_ value: String) -> Bool {
    value.wholeMatch(of: #/[a-fA-F0-9]{3,40}/#) != nil
  }

  static func isVersion(_ value: String) -> Bool {
    value.utf8.count <= 128
      && value.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+(-wave\.?[0-9]+(\.([a-f0-9]{7,40}|test))?)?(-test)?/#) != nil
  }

  package static func version(_ value: String) -> String {
    value == "not-supplied" || isVersion(value) ? value : "unavailable"
  }

  package static func revision(_ value: String) -> String {
    isRevision(value) ? value : "unavailable"
  }

  package static func operatingSystem(_ value: String) -> String {
    guard value.utf8.count <= 128,
      value.wholeMatch(of: #/(macOS|Version) [0-9]+(\.[0-9]+){1,2}( \(Build [0-9]+[A-Z][0-9]+[a-z]?\))?/#) != nil
    else { return "unavailable" }
    return value
  }

  package static func statusLines(_ snapshot: BrewMDMDaemonStatusSnapshot?) -> [String] {
    guard let snapshot else { return [] }
    var lines: [String] = []
    if let outcome = snapshot.complianceOutcome {
      lines.append("compliance-outcome: \(outcome.rawValue)")
    }
    if let active = snapshot.activeOperation {
      lines.append("active-operation-kind: \(active.operation.rawValue)")
    }
    if let recent = snapshot.recentOperation {
      lines.append("recent-operation-kind: \(recent.operation.rawValue)")
    }
    for state in Set(snapshot.upgradeDeferrals.map({ $0.state.rawValue })).sorted() {
      lines.append("upgrade-state: \(state)")
    }
    return lines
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
  public let policyState: BrewMDMDaemonPolicyState?

  public init(
    log: BrewMDMDaemonDiagnosticsLogExcerpt? = nil,
    appliedPolicyRevision: UInt64? = nil,
    policyState: BrewMDMDaemonPolicyState? = nil
  ) {
    self.log = log
    self.appliedPolicyRevision = appliedPolicyRevision
    self.policyState = policyState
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
