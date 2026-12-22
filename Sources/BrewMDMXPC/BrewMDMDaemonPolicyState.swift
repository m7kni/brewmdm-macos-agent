/// What the daemon can say about this Mac's package policy. Display only: it
/// conveys no policy authority, and enforcement never reads it.
public enum BrewMDMDaemonPolicyState: String, Equatable, Sendable {
  /// A verified policy is stored and enforced.
  case active
  /// The control plane's latest answer is that no policy is assigned.
  case notAssigned = "not-assigned"
  /// No policy could be verified, so managed Homebrew changes are refused.
  case unverified
}

public protocol BrewMDMDaemonPolicyStateRequesting: Sendable {
  /// Nil when the daemon does not report a policy state.
  func policyState() async throws -> BrewMDMDaemonPolicyState?
}
