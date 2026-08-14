import BrewMDMProtocol
import Foundation

/// A display-only projection of an administrator contact from verified policy state.
///
/// This deliberately decodes the retained canonical bytes, rather than the
/// tolerant known-key projection used for enforcement. The pinned protocol
/// decoder owns both the contact grammar and its byte bound.
package struct VerifiedPolicyAdministratorContactPresentation: Equatable, Sendable {
  package let email: String
}

package enum VerifiedPolicyAdministratorContactPresentationExtractor {
  package static func extract(
    from lastKnownGood: VerifiedPolicyLastKnownGood
  ) -> VerifiedPolicyAdministratorContactPresentation? {
    guard
      lastKnownGood.canonicalPayloadBytes.count
        <= EffectivePolicyV2Generated.canonicalPayloadBytes,
      let payload = try? EffectivePolicyProtocolV2.decodePayload(
        from: lastKnownGood.canonicalPayloadBytes
      ),
      let contact = payload.administratorContact
    else {
      return nil
    }
    return VerifiedPolicyAdministratorContactPresentation(email: contact.email)
  }
}

/// Read-only presentation access remains separate from the policy verifier.
package struct VerifiedPolicyAdministratorContactPresentationProvider<Store: PolicyTrustStore>: Sendable {
  private let store: Store

  package init(store: Store) {
    self.store = store
  }

  package func administratorContact(
    enforcementContext: PolicyEnforcementContext
  ) async throws -> VerifiedPolicyAdministratorContactPresentation? {
    do {
      return try await store.transaction { record in
        guard case .valid(let state) = record,
          let lastKnownGood = state.lastKnownGood,
          lastKnownGood.authenticatedEnvelopeDigest
            == enforcementContext.authenticatedEnvelopeDigest,
          lastKnownGood.effectiveRevision == enforcementContext.effectiveRevision
        else {
          throw PolicyTrustManagerError.stateUnavailable
        }
        return .noChange(
          VerifiedPolicyAdministratorContactPresentationExtractor.extract(
            from: lastKnownGood
          )
        )
      }
    } catch let error as PolicyTrustManagerError {
      throw error
    } catch let error as PolicyTrustStoreError {
      switch error {
      case .contention: throw PolicyTrustManagerError.contention
      case .persistenceFailure: throw PolicyTrustManagerError.persistenceFailure
      }
    } catch {
      throw PolicyTrustManagerError.stateUnavailable
    }
  }
}
