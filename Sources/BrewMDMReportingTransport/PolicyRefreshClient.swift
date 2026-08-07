import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol

package enum PolicyRefreshError: String, Error, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  case unavailable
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

  package init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any PolicyHTTPTransport,
    store: Store
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.store = store
  }

  package func refresh(
    authority: PolicyBootstrapAuthority
  ) async throws -> PolicyTrustAcceptance {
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

    let credential = try await acquireSession()
    let response = try await requestEffectivePolicy(credential: credential)
    if response.statusCode == 404 || response.statusCode == 503 {
      throw PolicyRefreshError.unavailable
    }
    guard response.statusCode == 200 else {
      throw PolicyRefreshError.responseRejected
    }
    let envelope: EffectivePolicyEnvelopeV2
    do {
      envelope = try EffectivePolicyProtocolV2.decodeEffectivePolicyEnvelope(from: response.body)
    } catch {
      throw PolicyRefreshError.responseRejected
    }
    do {
      return try await manager.accept(envelope)
    } catch {
      throw Self.mapManagerError(error)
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
}
