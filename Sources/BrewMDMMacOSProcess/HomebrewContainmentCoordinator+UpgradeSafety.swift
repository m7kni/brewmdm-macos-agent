import BrewMDMPolicy
import BrewMDMProtocol
import Foundation

extension HomebrewContainmentCoordinator {
    func evaluateUpgradeSafetyBeforePreflight(
        operation: HomebrewContainmentRemoteOperation,
        policy: PolicyEnforcementContext
    ) async throws -> HomebrewUpgradeSafetyProceedToken? {
        guard let upgradeSafetyGate else { return nil }
        switch await upgradeSafetyGate.evaluateBeforePreflight(
            operation: operation,
            policy: policy
        ) {
        case .proceed(let token):
            return token
        case .deferred(let retryAfterSeconds, let offerInvalidated):
            throw HomebrewContainmentCoordinatorError.upgradeSafetyDeferred(
                retryAfterSeconds: retryAfterSeconds,
                offerInvalidated: offerInvalidated
            )
        }
    }

    func recheckUpgradeSafetyBeforeStart(
        operation: HomebrewContainmentRemoteOperation,
        policy: PolicyEnforcementContext
    ) async throws -> HomebrewUpgradeSafetyProceedToken? {
        guard let upgradeSafetyGate else { return nil }
        switch await upgradeSafetyGate.finalLiveRecheckBeforeStart(
            operation: operation,
            policy: policy
        ) {
        case .proceed(let token):
            return token
        case .deferred(let retryAfterSeconds, let offerInvalidated):
            throw HomebrewContainmentCoordinatorError.upgradeSafetyDeferred(
                retryAfterSeconds: retryAfterSeconds,
                offerInvalidated: offerInvalidated
            )
        }
    }

    func recordUpgradeSafetyStarted(
        operation: HomebrewContainmentRemoteOperation,
        token: HomebrewUpgradeSafetyProceedToken?,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async {
        guard let upgradeSafetyGate,
              let token,
              let acceptedAt = await committer.acceptedStartTimestamp(for: operation.operationID)
        else { return }
        await upgradeSafetyGate.recordOperationStarted(
            operation: operation,
            acceptedAt: acceptedAt,
            observedBlockingProcesses: token.observedBlockingProcesses
        )
    }
}
