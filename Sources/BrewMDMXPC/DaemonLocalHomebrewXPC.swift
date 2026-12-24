import BrewMDMProtocol
import Foundation

/// The closed set of Homebrew changes a signed-in user may ask the daemon to
/// run in the managed prefix (macos-agent #440). Each maps to one fixed
/// containment invocation; nothing here is argv, an environment or a path.
public enum BrewMDMLocalHomebrewAction: String, Equatable, Sendable {
  case update
  case upgradeAll = "upgrade-all"
  case upgrade
  case install
  case uninstall
}

/// A validated local Homebrew request. Construction is the only validation:
/// update and upgrade-all carry no target, upgrade and install carry one
/// canonical formula, and uninstall carries one canonical formula or cask.
/// Cask install stays fail-closed and cask upgrade stays a remote operation.
public struct BrewMDMLocalHomebrewRequest: Equatable, Sendable {
  public let action: BrewMDMLocalHomebrewAction
  public let target: HomebrewPackageReferenceV1?

  public init?(action: BrewMDMLocalHomebrewAction, target: HomebrewPackageReferenceV1? = nil) {
    switch action {
    case .update, .upgradeAll:
      guard target == nil else { return nil }
    case .upgrade, .install:
      guard let target, target.kind == .formula, Self.isCanonical(target) else { return nil }
    case .uninstall:
      guard let target, Self.isCanonical(target) else { return nil }
    }
    self.action = action
    self.target = target
  }

  /// The user's operand as Homebrew spells it: a bare `git` names the core
  /// tap's formula (or the cask tap's cask), and `user/tap/name` stays as
  /// given. Anything that is not then canonical is refused, never rewritten.
  public init?(action: BrewMDMLocalHomebrewAction, operand: String, cask: Bool = false) {
    guard !operand.isEmpty else { return nil }
    let core = cask ? "homebrew/cask/" : "homebrew/core/"
    let identity = operand.utf8.contains(0x2F) ? operand : core + operand
    self.init(
      action: action,
      target: HomebrewPackageReferenceV1(kind: cask ? .cask : .formula, identity: identity)
    )
  }

  /// The name to show the user: the bare token for the core taps.
  public var displayName: String {
    guard let identity = target?.identity else { return "the package" }
    for core in ["homebrew/core/", "homebrew/cask/"] where identity.hasPrefix(core) {
      return String(identity.dropFirst(core.count))
    }
    return identity
  }

  private static func isCanonical(_ target: HomebrewPackageReferenceV1) -> Bool {
    guard !target.identity.isEmpty,
      UInt64(target.identity.utf8.count) <= CommandLimitsV1.packageIdentityUtf8Bytes,
      let canonical = try? canonicalizeHomebrewPackageReferencesV1([target])
    else { return false }
    return canonical == [target]
  }
}

/// What the daemon tells the user's `brew` about one forwarded request. It
/// carries no native output, path, package list or policy text.
public enum BrewMDMLocalHomebrewOutcome: String, Equatable, Sendable {
  case succeeded
  case refusedByPolicy = "refused-by-policy"
  case refusedByFleetLocalWritesPolicy = "refused-by-fleet-local-writes-policy"
  /// An upgrade of a formula with no newer version; nothing needed to run.
  case alreadyCurrent = "already-current"
  case notInstalled = "not-installed"
  case refusedByPackageMirror = "refused-by-package-mirror"
  case policyUnavailable = "policy-unavailable"
  case notPermitted = "not-permitted"
  case busy
  /// A containment report is still waiting for delivery, so this change may
  /// not have run. Nothing claims it succeeded.
  case recordingPending = "recording-pending"
  case failed
  case unavailable
}

/// Runs one admitted request through the containment coordinator as the
/// service account. The daemon supplies the production runner.
public protocol BrewMDMDaemonLocalHomebrewRunning: Sendable {
  func run(_ request: BrewMDMLocalHomebrewRequest) async -> BrewMDMLocalHomebrewOutcome
}

public protocol BrewMDMDaemonLocalHomebrewRequesting: Sendable {
  func localHomebrew(_ request: BrewMDMLocalHomebrewRequest) async throws -> BrewMDMLocalHomebrewOutcome
}

public final class BrewMDMDaemonLocalHomebrewXPCRequest: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let request: BrewMDMLocalHomebrewRequest

  public init(requestIdentifier: UUID, request: BrewMDMLocalHomebrewRequest) {
    self.requestIdentifier = requestIdentifier
    self.request = request
  }

  public required init?(coder: NSCoder) {
    guard
      let identifier = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID?,
      let rawAction = coder.decodeObject(of: NSString.self, forKey: "action") as String?,
      let action = BrewMDMLocalHomebrewAction(rawValue: rawAction)
    else { return nil }
    let rawKind = coder.decodeObject(of: NSString.self, forKey: "packageKind") as String?
    let identity = coder.decodeObject(of: NSString.self, forKey: "packageIdentity") as String?
    var target: HomebrewPackageReferenceV1?
    switch (rawKind, identity) {
    case (nil, nil):
      target = nil
    case let (kindValue?, identityValue?):
      guard let kind = HomebrewPackageKindV1(rawValue: kindValue) else { return nil }
      target = HomebrewPackageReferenceV1(kind: kind, identity: identityValue)
    default:
      return nil
    }
    guard let request = BrewMDMLocalHomebrewRequest(action: action, target: target) else { return nil }
    requestIdentifier = identifier
    self.request = request
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    coder.encode(request.action.rawValue as NSString, forKey: "action")
    if let target = request.target {
      coder.encode(target.kind.rawValue as NSString, forKey: "packageKind")
      coder.encode(target.identity as NSString, forKey: "packageIdentity")
    }
  }
}

public final class BrewMDMDaemonLocalHomebrewXPCReply: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let outcome: BrewMDMLocalHomebrewOutcome

  public init(requestIdentifier: UUID, outcome: BrewMDMLocalHomebrewOutcome) {
    self.requestIdentifier = requestIdentifier
    self.outcome = outcome
  }

  public required init?(coder: NSCoder) {
    guard
      let identifier = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID?,
      let rawOutcome = coder.decodeObject(of: NSString.self, forKey: "outcome") as String?,
      let outcome = BrewMDMLocalHomebrewOutcome(rawValue: rawOutcome)
    else { return nil }
    requestIdentifier = identifier
    self.outcome = outcome
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    coder.encode(outcome.rawValue as NSString, forKey: "outcome")
  }
}

public enum BrewMDMDaemonLocalHomebrewReplyValidator {
  public static func outcome(
    _ reply: BrewMDMDaemonLocalHomebrewXPCReply,
    for requestIdentifier: UUID
  ) throws -> BrewMDMLocalHomebrewOutcome {
    guard reply.requestIdentifier == requestIdentifier else {
      throw BrewMDMDaemonStatusClientError.replyMismatch
    }
    return reply.outcome
  }
}
