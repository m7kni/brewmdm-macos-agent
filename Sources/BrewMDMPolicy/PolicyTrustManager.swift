import BrewMDMProtocol
import CryptoKit
import Foundation

package final class PolicyBootstrapAuthority: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable
{
  fileprivate let context: PolicyTrustBootstrapContextV2

  // Package scope lets the daemon mint this capability only from its
  // integrity-checked enrollment binding. It remains unavailable to external
  // consumers and carries no printable authority fields.
  package init(
    instanceId: String,
    deviceId: String,
    activeDeviceKeyFingerprint: String,
    deviceAuthorityVersion: UInt64,
    canonicalOrigin: String,
    expectedPolicyKeyEpoch: UInt64
  ) {
    context = PolicyTrustBootstrapContextV2(
      instanceId: instanceId,
      deviceId: deviceId,
      activeDeviceKeyFingerprint: activeDeviceKeyFingerprint,
      deviceAuthorityVersion: deviceAuthorityVersion,
      canonicalOrigin: canonicalOrigin,
      expectedPolicyKeyEpoch: expectedPolicyKeyEpoch
    )
  }

  package var description: String { "PolicyBootstrapAuthority(<redacted>)" }
  package var debugDescription: String { description }
  package var customMirror: Mirror {
    Mirror(self, children: ["value": "<redacted>"], displayStyle: .class)
  }
}

package enum PolicyTrustAcceptance: Equatable, Sendable {
  case accepted
  case idempotent
}

package enum PolicyTrustBootstrapRequirement: Equatable, Sendable {
  case notRequired
  case absentState
  case authorityChanged
}

/// A launch must still have the policy admitted by the coordinator. Only the
/// durable store can hold publication across the synchronous spawn call.
package struct PolicyLaunchGuard: Sendable {
  fileprivate let store: DarwinAtomicPolicyTrustStore?
  fileprivate let verify: @Sendable (PolicyTrustStoreRecord) throws -> PolicyPinnedTrustV2

  package enum Refusal: Error, Equatable { case packageDenied, localWritesDenied, unavailable }

  package func withCurrentPolicy<Result: Sendable>(
    _ spawn: (PolicyPinnedTrustV2) throws -> Result
  ) throws -> Result {
    guard let store else { throw Refusal.unavailable }
    do {
      return try store.withCurrentRecord { record in try spawn(verify(record)) }
    } catch is PolicyTrustStoreError {
      throw Refusal.unavailable
    }
  }
}

package struct PolicyEnforcementContext: Sendable {
  package let launchGuard: PolicyLaunchGuard
  package let pinnedTrust: PolicyPinnedTrustV2
  package let evaluator: OfflinePolicyEvaluator
  package let effectiveRevision: UInt64
  package let authenticatedEnvelopeDigest: String
  package let catalogueFormulaIdentities: [String]
  package let upgradeSafety: EffectivePolicyEnvelopeV2UpgradeSafety?
  /// Applies only to mutations forwarded from the local brew command.
  package let localHomebrewWrites: LocalHomebrewWritesV1?
  package let versionCeilings: [VersionCeilingV1]?
  /// The pinned enrolment the policy is bound to, for evidence that must name it.
  package let instanceId: String
  package let deviceId: String
  /// The taps the signed policy trusts, each with the remote it was signed with.
  package var tapTrust: [TapTrustEntryV1]? = nil
}

package enum PolicyTrustManagerError: String, Error, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  case bootstrapRejected = "bootstrap-rejected"
  case transitionRejected = "transition-rejected"
  case bundleRejected = "bundle-rejected"
  case rollback
  case equivocation
  case authorityChanged = "policy-authority-changed"
  case stateUnavailable = "state-unavailable"
  case contention
  case persistenceFailure = "persistence-failure"

  package var description: String { rawValue }
  package var debugDescription: String { rawValue }
}

package struct PolicyTrustManager<Store: PolicyTrustStore>: Sendable {
  private let store: Store

  package init(store: Store) {
    self.store = store
  }

  package func bootstrap(
    _ bootstrap: PolicyTrustBootstrapV2,
    authority: PolicyBootstrapAuthority
  ) async throws {
    do {
      try await store.transaction { record in
        switch record {
        case .absent:
          return try Self.verifiedBootstrapReplacement(
            bootstrap,
            authority: authority,
            replacing: nil
          )
        case .valid:
          throw PolicyTrustManagerError.bootstrapRejected
        case .corrupt:
          throw PolicyTrustManagerError.stateUnavailable
        }
      }
    } catch {
      throw Self.mapStoreError(error, fallback: .bootstrapRejected)
    }
  }

  package func reconcile(
    _ bootstrap: PolicyTrustBootstrapV2,
    authority: PolicyBootstrapAuthority
  ) async throws {
    do {
      try await store.transaction { record in
        switch record {
        case .absent:
          throw PolicyTrustManagerError.bootstrapRejected
        case .valid(let current):
          return try Self.verifiedBootstrapReplacement(
            bootstrap,
            authority: authority,
            replacing: current
          )
        case .corrupt:
          throw PolicyTrustManagerError.stateUnavailable
        }
      }
    } catch {
      throw Self.mapStoreError(error, fallback: .bootstrapRejected)
    }
  }

  package func bootstrapRequirement(
    authority: PolicyBootstrapAuthority
  ) async throws -> PolicyTrustBootstrapRequirement {
    do {
      return try await store.transaction { record in
        switch record {
        case .absent:
          return .noChange(.absentState)
        case .valid(let current):
          let pinned = current.pinnedTrust
          if pinned.instanceId == authority.context.instanceId,
            pinned.deviceId == authority.context.deviceId
          {
            return .noChange(.notRequired)
          }
          return .noChange(.authorityChanged)
        case .corrupt:
          throw PolicyTrustManagerError.stateUnavailable
        }
      }
    } catch {
      throw Self.mapStoreError(error, fallback: .stateUnavailable)
    }
  }

  package func transition(_ transition: PolicyTrustTransitionV2) async throws {
    do {
      try await store.transaction { record in
        guard case .valid(let current) = record else {
          throw PolicyTrustManagerError.stateUnavailable
        }
        guard Self.hasCompleteTransitionRootChain(current) else {
          throw PolicyTrustManagerError.transitionRejected
        }
        do {
          let successorTrust = try EffectivePolicyProtocolV2.verifyTransition(
            transition,
            pinned: current.pinnedTrust
          )
          let successor = try VerifiedPolicyStateCodec.transition(
            current,
            to: successorTrust
          )
          return .replace(successor, ())
        } catch {
          throw PolicyTrustManagerError.transitionRejected
        }
      }
    } catch {
      throw Self.mapStoreError(error, fallback: .transitionRejected)
    }
  }

  package func accept(
    _ envelope: EffectivePolicyEnvelopeV2
  ) async throws -> PolicyTrustAcceptance {
    do {
      return try await accept(TolerantEffectivePolicyEnvelope(envelope: envelope))
    } catch let error as PolicyTrustManagerError {
      throw error
    } catch {
      throw PolicyTrustManagerError.bundleRejected
    }
  }

  package func accept(
    _ candidateEnvelope: TolerantEffectivePolicyEnvelope
  ) async throws -> PolicyTrustAcceptance {
    try await accept(candidateEnvelope, v9Capabilities: MacEffectivePolicyReader.v9Capabilities)
  }

  func accept(
    _ candidateEnvelope: TolerantEffectivePolicyEnvelope,
    v9Capabilities: Set<String>
  ) async throws -> PolicyTrustAcceptance {
    do {
      return try await store.transaction { record in
        guard case .valid(let current) = record else {
          throw PolicyTrustManagerError.stateUnavailable
        }

        let candidate: VerifiedPolicyState
        do {
          // The codec invokes only the protocol's pinned-trust verifier and
          // derives the exact authenticated envelope and canonical payload.
          candidate = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: current.pinnedTrust,
            candidate: candidateEnvelope,
            v9Capabilities: v9Capabilities
          )
        } catch {
          throw PolicyTrustManagerError.bundleRejected
        }
        guard let candidateLastKnownGood = candidate.lastKnownGood else {
          throw PolicyTrustManagerError.bundleRejected
        }

        let previous = current.lastKnownGood.map(Self.monotonicState)
        let update: PolicyMonotonicUpdateV2
        do {
          update = try EffectivePolicyProtocolV2.assessMonotonicUpdate(
            previous: previous,
            candidate: Self.monotonicState(candidateLastKnownGood)
          )
        } catch EffectivePolicyProtocolError.rollback {
          throw PolicyTrustManagerError.rollback
        } catch EffectivePolicyProtocolError.equivocation {
          throw PolicyTrustManagerError.equivocation
        } catch {
          throw PolicyTrustManagerError.bundleRejected
        }

        // A legacy projection cannot withdraw a newer reader's terms.
        if let floor = current.lastKnownGood?.protocolVersion,
           floor >= UInt8(effectivePolicyProtocolVersionV9), candidateLastKnownGood.protocolVersion < floor,
           !Self.withdrawsTapTrust(from: floor, to: candidateLastKnownGood.protocolVersion) {
          throw PolicyTrustManagerError.rollback
        }

        switch update {
        case .accepted:
          return .replace(candidate, .accepted)
        case .idempotent:
          return .noChange(.idempotent)
        }
      }
    } catch {
      throw Self.mapStoreError(error, fallback: .bundleRejected)
    }
  }

  /// The control plane signs v11 for a session without a confirmed enrolment
  /// pair, so a Mac can move from v12 back to v11. The revisions above are
  /// already monotonic, v11 carries every other v12 term, and what it leaves out
  /// is the managed tap list, which this withdraws.
  private static func withdrawsTapTrust(from floor: UInt8, to version: UInt8) -> Bool {
    floor == UInt8(CombinedPolicyV12.protocolVersion) && version == UInt8(ScriptAuthorityV3.protocolVersion)
  }

  /// The accepted policy itself, under the same authority check as enforcement.
  package func acceptedPolicy(
    authority: PolicyBootstrapAuthority
  ) async throws -> VerifiedPolicyLastKnownGood {
    do {
      return try await store.transaction { record in
        return .noChange(try Self.enforcementAuthority(record, authority: authority).1)
      }
    } catch {
      throw Self.mapStoreError(error, fallback: .stateUnavailable)
    }
  }

  package func enforcementContext(
    authority: PolicyBootstrapAuthority
  ) async throws -> PolicyEnforcementContext {
    do {
      return try await withEnforcementContext(authority: authority) { $0 }
    } catch {
      throw Self.mapStoreError(error, fallback: .stateUnavailable)
    }
  }

  /// The open default for a device the control plane has just reported has no
  /// policy assigned (macos-agent #665). It needs the verified pinned trust and
  /// no accepted policy, so a missing, damaged or policy-bearing state never
  /// opens the device. The caller holds the control plane's current "no policy
  /// assigned" answer; this method cannot check it. The launch guard refuses at
  /// spawn once the stored record is anything other than that same trust.
  package func openDefaultEnforcementContext(
    authority: PolicyBootstrapAuthority
  ) async throws -> PolicyEnforcementContext {
    do {
      return try await store.transaction { record in
        let pinned = try Self.openDefaultAuthority(record, authority: authority)
        let launchGuard = PolicyLaunchGuard(store: store as? DarwinAtomicPolicyTrustStore) { record in
          guard let current = try? Self.openDefaultAuthority(record, authority: authority),
                current == pinned else { throw PolicyLaunchGuard.Refusal.unavailable }
          return current
        }
        return .noChange(PolicyEnforcementContext(
          launchGuard: launchGuard,
          pinnedTrust: pinned,
          evaluator: .openDefault,
          effectiveRevision: 0,
          authenticatedEnvelopeDigest: Self.openDefaultDigest,
          catalogueFormulaIdentities: [],
          upgradeSafety: nil,
          localHomebrewWrites: nil,
          versionCeilings: nil,
          instanceId: pinned.instanceId,
          deviceId: pinned.deviceId
        ))
      }
    } catch {
      throw Self.mapStoreError(error, fallback: .stateUnavailable)
    }
  }

  /// Names the open default in reports; it is no signed envelope's digest.
  private static var openDefaultDigest: String {
    EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: Data("brewmdm-open-default-policy-v1".utf8)))
    )
  }

  private static func openDefaultAuthority(
    _ record: PolicyTrustStoreRecord,
    authority: PolicyBootstrapAuthority
  ) throws -> PolicyPinnedTrustV2 {
    guard case .valid(let state) = record, case .trustOnly = state else {
      throw PolicyTrustManagerError.stateUnavailable
    }
    let pinned = state.pinnedTrust
    guard pinned.instanceId == authority.context.instanceId,
      pinned.deviceId == authority.context.deviceId,
      pinned.policyKeyEpoch >= authority.context.expectedPolicyKeyEpoch
    else {
      throw PolicyTrustManagerError.authorityChanged
    }
    return pinned
  }

  /// Decide admission synchronously under the same store transaction as policy
  /// publication. Do not re-enter the store or execute work in the callback.
  package func withEnforcementContext<Result: Sendable>(
    authority: PolicyBootstrapAuthority,
    _ decide: @Sendable (PolicyEnforcementContext) throws -> Result
  ) async throws -> Result {
    try await store.transaction { record in
      let (pinned, lastKnownGood) = try Self.enforcementAuthority(record, authority: authority)
      let digest = lastKnownGood.authenticatedEnvelopeDigest
      let hadCeilings = lastKnownGood.versionCeilings != nil
      let launchGuard = PolicyLaunchGuard(store: store as? DarwinAtomicPolicyTrustStore) { record in
        guard let (current, policy) = try? Self.enforcementAuthority(record, authority: authority),
              current == pinned else { throw PolicyLaunchGuard.Refusal.unavailable }
        guard policy.authenticatedEnvelopeDigest == digest else {
          if policy.localHomebrewWrites == .deny { throw PolicyLaunchGuard.Refusal.localWritesDenied }
          if !hadCeilings, policy.versionCeilings != nil { throw PolicyLaunchGuard.Refusal.packageDenied }
          // An unrelated refresh invalidates the decision, not the package.
          throw PolicyLaunchGuard.Refusal.unavailable
        }
        return current
      }
      return .noChange(try decide(PolicyEnforcementContext(
        launchGuard: launchGuard,
        pinnedTrust: pinned,
        evaluator: OfflinePolicyEvaluator(lastKnownGood: lastKnownGood),
        effectiveRevision: lastKnownGood.effectiveRevision,
        authenticatedEnvelopeDigest: lastKnownGood.authenticatedEnvelopeDigest,
        catalogueFormulaIdentities: Self.catalogueFormulaIdentities(lastKnownGood.payload.formulae),
        upgradeSafety: lastKnownGood.payload.upgradeSafety,
        localHomebrewWrites: lastKnownGood.localHomebrewWrites,
        versionCeilings: lastKnownGood.versionCeilings,
        instanceId: pinned.instanceId,
        deviceId: pinned.deviceId,
        tapTrust: lastKnownGood.tapTrust
      )))
    }
  }

  private static func enforcementAuthority(
    _ record: PolicyTrustStoreRecord,
    authority: PolicyBootstrapAuthority
  ) throws -> (PolicyPinnedTrustV2, VerifiedPolicyLastKnownGood) {
    guard case .valid(let state) = record, let lastKnownGood = state.lastKnownGood else {
      throw PolicyTrustManagerError.stateUnavailable
    }
    let pinned = state.pinnedTrust
    guard pinned.instanceId == authority.context.instanceId,
      pinned.deviceId == authority.context.deviceId,
      pinned.policyKeyEpoch >= authority.context.expectedPolicyKeyEpoch
    else {
      throw PolicyTrustManagerError.authorityChanged
    }
    return (pinned, lastKnownGood)
  }

  /// The same checked authority as enforcementContext, without a suspension
  /// point for the grant verifier at the process launch boundary.
  package func currentPinnedTrust(authority: PolicyBootstrapAuthority) throws -> PolicyPinnedTrustV2
    where Store == DarwinAtomicPolicyTrustStore
  {
    do {
      return try Self.enforcementAuthority(store.currentRecord(), authority: authority).0
    } catch {
      throw Self.mapStoreError(error, fallback: .stateUnavailable)
    }
  }

  private static func catalogueFormulaIdentities(
    _ rules: EffectivePolicyRulesV2
  ) -> [String] {
    let prohibited = Set(rules.prohibited)
    return Array(Set(rules.allowed + rules.required).subtracting(prohibited)).sorted {
      $0.utf8.lexicographicallyPrecedes($1.utf8)
    }
  }

  private static func verifiedBootstrapReplacement(
    _ bootstrap: PolicyTrustBootstrapV2,
    authority: PolicyBootstrapAuthority,
    replacing current: VerifiedPolicyState?
  ) throws -> PolicyTrustStoreMutation<Void> {
    let pinned: PolicyPinnedTrustV2
    do {
      pinned = try EffectivePolicyProtocolV2.verifyBootstrap(
        bootstrap,
        context: authority.context
      )
    } catch {
      throw PolicyTrustManagerError.bootstrapRejected
    }

    if let current {
      let existing = current.pinnedTrust
      guard existing.instanceId != pinned.instanceId
        || existing.deviceId != pinned.deviceId
      else {
        // The same authority can advance only through the signed transition
        // and monotonic envelope paths; bootstrap never repins it.
        throw PolicyTrustManagerError.bootstrapRejected
      }
      if existing.instanceId == pinned.instanceId {
        // Re-enrolment within one authority may change only the device-bound
        // coordinate. Root changes still require the existing transition path.
        guard existing.policyKeyEpoch == pinned.policyKeyEpoch,
          existing.policyRootPublicKey == pinned.policyRootPublicKey,
          existing.policyRootFingerprint == pinned.policyRootFingerprint
        else {
          throw PolicyTrustManagerError.bootstrapRejected
        }
      }
      // A different instance is a distinct authority namespace. The fresh
      // enrollment-bound bootstrap has already been verified above, so its
      // epoch may legitimately collide with the previous instance's epoch.
    }

    do {
      let replacement = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: pinned)
      return .replace(replacement, ())
    } catch {
      throw PolicyTrustManagerError.bootstrapRejected
    }
  }

  private static func monotonicState(
    _ state: VerifiedPolicyLastKnownGood
  ) -> PolicyMonotonicStateV2 {
    PolicyMonotonicStateV2(
      signingKeyEpoch: state.cachedPolicySigningEpoch,
      baselineRevision: state.baselineRevision,
      effectiveRevision: state.effectiveRevision,
      authenticatedEnvelopeDigest: state.authenticatedEnvelopeDigest,
      canonicalPayloadSha256: state.canonicalPayloadDigest,
      authenticatedEnvelopeBytes: state.authenticatedEnvelopeBytes,
      canonicalPayloadBytes: state.canonicalPayloadBytes
    )
  }

  private static func hasCompleteTransitionRootChain(
    _ state: VerifiedPolicyState
  ) -> Bool {
    guard let lastKnownGood = state.lastKnownGood else { return true }
    let active = state.pinnedTrust
    let verification = lastKnownGood.verificationIdentity
    return verification.instanceId == active.instanceId
      && verification.deviceId == active.deviceId
      && verification.signingKeyEpoch == active.policyKeyEpoch
      && verification.rootPublicKey == active.policyRootPublicKey
      && verification.rootFingerprint == active.policyRootFingerprint
  }

  private static func mapStoreError(
    _ error: any Error,
    fallback: PolicyTrustManagerError
  ) -> PolicyTrustManagerError {
    if let error = error as? PolicyTrustManagerError {
      return error
    }
    switch error as? PolicyTrustStoreError {
    case .contention:
      return .contention
    case .persistenceFailure:
      return .persistenceFailure
    case nil:
      return fallback
    }
  }
}
