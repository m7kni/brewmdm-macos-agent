import BrewMDMProtocol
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

package struct PolicyEnforcementContext: Sendable {
  package let evaluator: OfflinePolicyEvaluator
  package let effectiveRevision: UInt64
  package let authenticatedEnvelopeDigest: String
  package let catalogueFormulaIdentities: [String]
}

package enum PolicyTrustManagerError: String, Error, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  case bootstrapRejected = "bootstrap-rejected"
  case transitionRejected = "transition-rejected"
  case bundleRejected = "bundle-rejected"
  case rollback
  case equivocation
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
          do {
            let pinned = try EffectivePolicyProtocolV2.verifyBootstrap(
              bootstrap,
              context: authority.context
            )
            let state = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: pinned)
            return .replace(state, ())
          } catch {
            throw PolicyTrustManagerError.bootstrapRejected
          }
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
            envelope: envelope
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

  package func enforcementContext() async throws -> PolicyEnforcementContext {
    do {
      return try await store.transaction { record in
        guard case .valid(let state) = record,
          let lastKnownGood = state.lastKnownGood
        else {
          throw PolicyTrustManagerError.stateUnavailable
        }
        return .noChange(PolicyEnforcementContext(
          evaluator: OfflinePolicyEvaluator(lastKnownGood: lastKnownGood),
          effectiveRevision: lastKnownGood.effectiveRevision,
          authenticatedEnvelopeDigest: lastKnownGood.authenticatedEnvelopeDigest,
          catalogueFormulaIdentities: Self.catalogueFormulaIdentities(
            lastKnownGood.payload.formulae
          )
        ))
      }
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
