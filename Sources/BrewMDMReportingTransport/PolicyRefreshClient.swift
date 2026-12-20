import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import Foundation

package enum PolicyRefreshError: String, Error, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  case unavailable
  case noPolicyAssigned = "no-policy-assigned"
  case authorityChanged = "policy-authority-changed"
  case stateUnavailable = "state-unavailable"
  case responseRejected = "response-rejected"
  case cancelled

  package var description: String { rawValue }
  package var debugDescription: String { rawValue }
}

package struct PolicyRefreshClient<Store: PolicyTrustStore>: Sendable {
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any PolicyHTTPTransport
  private let store: Store
  private let acknowledgementReporter: PolicyApplicationAcknowledgementReporter?
  private let versionLockReceiptReporter: VersionLockApplicationReceiptReporter?

  package init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any PolicyHTTPTransport,
    store: Store,
    acknowledgementReporter: PolicyApplicationAcknowledgementReporter? = nil,
    versionLockReceiptReporter: VersionLockApplicationReceiptReporter? = nil
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.store = store
    self.acknowledgementReporter = acknowledgementReporter
    self.versionLockReceiptReporter = versionLockReceiptReporter
  }

  package func refresh(
    authority: PolicyBootstrapAuthority
  ) async throws -> PolicyTrustAcceptance {
    try await refreshOnline(authority: authority).acceptance
  }

  /// Only the current network response may supply script authority, never the cache.
  package func refreshOnline(
    authority: PolicyBootstrapAuthority, scriptSession: DeviceSessionCredential? = nil
  ) async throws -> (acceptance: PolicyTrustAcceptance, originalV11: Data?) {
    let manager = PolicyTrustManager(store: store)
    let bootstrapRequirement: PolicyTrustBootstrapRequirement
    do {
      bootstrapRequirement = try await manager.bootstrapRequirement(authority: authority)
    } catch {
      throw Self.mapManagerError(error)
    }

    if bootstrapRequirement != .notRequired {
      do {
        let credential = try await acquireSession()
        let response = try await requestBootstrap(credential: credential)
        if response.statusCode == 503 {
          throw PolicyRefreshError.unavailable
        }
        guard response.statusCode == 200 else {
          throw PolicyRefreshError.responseRejected
        }
        let bootstrap: PolicyTrustBootstrapV2
        do {
          bootstrap = try EffectivePolicyProtocolV2.decodeBootstrap(from: response.body)
        } catch {
          throw PolicyRefreshError.responseRejected
        }
        do {
          switch bootstrapRequirement {
          case .absentState:
            try await manager.bootstrap(bootstrap, authority: authority)
          case .authorityChanged:
            try await manager.reconcile(bootstrap, authority: authority)
          case .notRequired:
            preconditionFailure("bootstrap request requires a frozen reconciliation disposition")
          }
        } catch {
          throw Self.mapManagerError(error)
        }
      } catch PolicyRefreshError.cancelled, is CancellationError {
        throw PolicyRefreshError.cancelled
      } catch {
        if bootstrapRequirement == .authorityChanged {
          throw PolicyRefreshError.authorityChanged
        }
        throw error
      }
    }

    var credential = try await acquireSession()
    var response = try await requestEffectivePolicy(credential: credential)
    if response.statusCode == 401 {
      await sessionAcquirer.invalidateSession(rejectedCredential: credential)
      credential = try await acquireSession()
      response = try await requestEffectivePolicy(credential: credential)
    }
    try Self.classifyEffectivePolicyStatus(response.statusCode)
    guard response.statusCode == 200 else {
      throw PolicyRefreshError.responseRejected
    }
    let envelope: TolerantEffectivePolicyEnvelope
    do {
      envelope = try TolerantEffectivePolicyEnvelope.decode(response.body)
    } catch {
      throw PolicyRefreshError.responseRejected
    }
    do {
      let acceptance = try await manager.accept(envelope)
      await recordPolicyAcknowledgement(
        envelope, metadata: response.policyDelivery, outcome: .applied, reason: nil
      )
      await recordVersionLockReceipt(envelope, outcome: .applied, reason: nil)
      // A replacement bearer can refresh regular policy, but its response
      // cannot inherit readiness from a previous session.
      return (acceptance, credential === scriptSession ? envelope.originalV11 : nil)
    } catch {
      let refreshError = Self.mapManagerError(error)
      switch refreshError {
      case .responseRejected:
        if !(await isOlderDuplicateRollback(error, envelope: envelope)) {
          await recordPolicyAcknowledgement(
            envelope, metadata: response.policyDelivery, outcome: .refused, reason: Self.refusalReason(error)
          )
          await recordVersionLockReceipt(
            envelope, outcome: .refused, reason: Self.refusalReason(error))
        }
      case .stateUnavailable, .unavailable:
        await recordPolicyAcknowledgement(
          envelope, metadata: response.policyDelivery, outcome: .failed, reason: Self.failureReason(error)
        )
        await recordVersionLockReceipt(
          envelope, outcome: .failed, reason: Self.failureReason(error))
      case .noPolicyAssigned, .authorityChanged, .cancelled:
        break
      }
      throw refreshError
    }
  }

  private func recordPolicyAcknowledgement(
    _ envelope: TolerantEffectivePolicyEnvelope,
    metadata: PolicyDeliveryMetadata,
    outcome: PolicyApplicationOutcomeV1,
    reason: String?
  ) async {
    // Never fall back to a legacy receipt for a malformed field. Policy trust
    // and application (including the separate version-lock receipt) are unchanged.
    guard metadata != .invalid else { return }
    let deliveryID: PolicyDeliveryID?
    if outcome == .applied, case .valid(let id) = metadata {
      deliveryID = id
    } else {
      deliveryID = nil
    }
    await acknowledgementReporter?.recordAndDeliver(
      effectiveRevision: envelope.envelope.effectiveRevision,
      outcome: outcome, reason: reason, deliveryID: deliveryID
    )
  }

  private func recordVersionLockReceipt(
    _ envelope: TolerantEffectivePolicyEnvelope,
    outcome: VersionLockOutcomeV1,
    reason: String?
  ) async {
    guard let assignment = envelope.versionLockAssignment else { return }
    await versionLockReceiptReporter?.recordAndDeliver(
      assignment: assignment, outcome: outcome, reason: reason
    )
  }

  private func isOlderDuplicateRollback(
    _ error: any Error,
    envelope: TolerantEffectivePolicyEnvelope
  ) async -> Bool {
    guard (error as? PolicyTrustManagerError) == .rollback else { return false }
    return (try? await store.transaction { record in
      guard case .valid(let current) = record, let lastKnownGood = current.lastKnownGood else {
        return .noChange(false)
      }
      return .noChange(
        envelope.envelope.signingKeyEpoch <= lastKnownGood.cachedPolicySigningEpoch
          && envelope.envelope.baselineRevision <= lastKnownGood.baselineRevision
          && envelope.envelope.effectiveRevision <= lastKnownGood.effectiveRevision
      )
    }) ?? false
  }

  private static func classifyEffectivePolicyStatus(_ statusCode: Int) throws {
    switch statusCode {
    case 404:
      throw PolicyRefreshError.noPolicyAssigned
    case 503:
      throw PolicyRefreshError.unavailable
    default:
      return
    }
  }

  private func acquireSession() async throws -> DeviceSessionCredential {
    do {
      return try await sessionAcquirer.acquireSession()
    } catch DeviceSessionAcquisitionError.cancelled, is CancellationError {
      throw PolicyRefreshError.cancelled
    } catch {
      throw PolicyRefreshError.unavailable
    }
  }

  private func requestBootstrap(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    do {
      return try await transport.policyTrustBootstrap(credential: credential)
    } catch AgentHTTPTransportError.cancelled, is CancellationError {
      throw PolicyRefreshError.cancelled
    } catch {
      throw PolicyRefreshError.unavailable
    }
  }

  private func requestEffectivePolicy(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    do {
      return try await transport.effectivePolicy(credential: credential)
    } catch AgentHTTPTransportError.cancelled, is CancellationError {
      throw PolicyRefreshError.cancelled
    } catch {
      throw PolicyRefreshError.unavailable
    }
  }

  static func mapManagerError(_ error: any Error) -> PolicyRefreshError {
    switch error as? PolicyTrustManagerError {
    case .authorityChanged:
      .authorityChanged
    case .stateUnavailable:
      .stateUnavailable
    case .contention, .persistenceFailure:
      .unavailable
    case .bootstrapRejected, .transitionRejected, .bundleRejected, .rollback, .equivocation:
      .responseRejected
    case nil:
      .responseRejected
    }
  }

  private static func refusalReason(_ error: any Error) -> String {
    switch error as? PolicyTrustManagerError {
    case .bundleRejected: "bundle-rejected"
    case .rollback: "rollback"
    case .equivocation: "equivocation"
    default: "bundle-rejected"
    }
  }

  private static func failureReason(_ error: any Error) -> String {
    switch error as? PolicyTrustManagerError {
    case .stateUnavailable: "state-unavailable"
    case .contention: "contention"
    case .persistenceFailure: "persistence-failure"
    default: "persistence-failure"
    }
  }
}
