import BrewMDMProtocol
import Foundation

package final class PolicyBootstrapAuthority: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable
{
  fileprivate let context: PolicyTrustBootstrapContextV1

  // This initializer is deliberately module-internal. Tests can exercise the
  // boundary through @testable import, but no current runtime target can mint
  // enrollment authority. A future reviewed enrollment adapter must add the
  // package-scoped issuance seam that creates this capability.
  init(
    organizationId: String,
    deviceId: String,
    activeDeviceKeyFingerprint: String,
    deviceAuthorityVersion: UInt64,
    canonicalOrigin: String,
    expectedPolicyKeyEpoch: UInt64
  ) {
    context = PolicyTrustBootstrapContextV1(
      organizationId: organizationId,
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
    _ bootstrap: PolicyTrustBootstrapV1,
    authority: PolicyBootstrapAuthority
  ) async throws {
    do {
      try await store.transaction { record in
        switch record {
        case .absent:
          do {
            let pinned = try EffectivePolicyProtocolV1.verifyBootstrap(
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

  package func transition(_ transition: PolicyTrustTransitionV1) async throws {
    do {
      try await store.transaction { record in
        guard case .valid(let current) = record else {
          throw PolicyTrustManagerError.stateUnavailable
        }
        guard Self.hasCompleteTransitionRootChain(current) else {
          throw PolicyTrustManagerError.transitionRejected
        }
        do {
          let successorTrust = try EffectivePolicyProtocolV1.verifyTransition(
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
    _ envelope: EffectivePolicyEnvelopeV1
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
        let update: PolicyMonotonicUpdateV1
        do {
          update = try EffectivePolicyProtocolV1.assessMonotonicUpdate(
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

  private static func monotonicState(
    _ state: VerifiedPolicyLastKnownGood
  ) -> PolicyMonotonicStateV1 {
    PolicyMonotonicStateV1(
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
    return verification.organizationId == active.organizationId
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
