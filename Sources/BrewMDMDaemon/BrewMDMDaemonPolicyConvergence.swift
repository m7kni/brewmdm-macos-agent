import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation

package enum BrewMDMDaemonPolicyRefreshAttempt: Equatable, Sendable {
    case converged
    case retryableFailure(BrewMDMDaemonBlockingReason)
    case terminalFailure(BrewMDMDaemonBlockingReason)
    case cancelled
}

package enum BrewMDMDaemonPolicyConvergenceOutcome: Equatable, Sendable {
    case converged
    case notConverging
    case cancelled
}

package struct BrewMDMDaemonPolicyConvergence: Sendable {
    private let statusUpdater: any BrewMDMDaemonStatusUpdating
    private let sleep: @Sendable (UInt64) async throws -> Void

    package init(
        statusUpdater: any BrewMDMDaemonStatusUpdating,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.statusUpdater = statusUpdater
        self.sleep = sleep
    }

    package func run(
        attempt: @escaping @Sendable () async -> BrewMDMDaemonPolicyRefreshAttempt
    ) async -> BrewMDMDaemonPolicyConvergenceOutcome {
        let maximumAttempts = Int(DaemonRuntimeLimitsV1.policyRefreshMaximumAttempts)
        precondition(maximumAttempts > 0)
        var retryDelay = UInt64(DaemonRuntimeLimitsV1.policyRefreshRetryBaseSeconds)
        let maximumRetryDelay = UInt64(
            DaemonRuntimeLimitsV1.policyRefreshRetryMaximumSeconds
        )
        precondition(retryDelay > 0 && maximumRetryDelay >= retryDelay)

        for attemptIndex in 0 ..< maximumAttempts {
            switch await attempt() {
            case .converged:
                return .converged
            case .cancelled:
                return .cancelled
            case .terminalFailure(let reason):
                recordTerminalFailure(reason: reason)
                return .notConverging
            case .retryableFailure(let reason):
                guard attemptIndex + 1 < maximumAttempts else {
                    recordTerminalFailure(reason: reason)
                    return .notConverging
                }
                do {
                    try await sleep(retryDelay)
                } catch {
                    return .cancelled
                }
                let doubled = retryDelay.multipliedReportingOverflow(by: 2)
                retryDelay = doubled.overflow
                    ? maximumRetryDelay
                    : min(maximumRetryDelay, doubled.partialValue)
            }
        }
        preconditionFailure("positive generated attempt bound exhausted without an outcome")
    }

    package static func refreshAttempt(
        for error: PolicyRefreshError
    ) -> BrewMDMDaemonPolicyRefreshAttempt {
        switch error {
        case .unavailable:
            .retryableFailure(.policyTrustUnavailable)
        case .authorityChanged:
            .retryableFailure(.policyAuthorityChanged)
        case .stateUnavailable, .responseRejected:
            .terminalFailure(.policyTrustUnavailable)
        case .cancelled:
            .cancelled
        }
    }

    private func recordTerminalFailure(reason: BrewMDMDaemonBlockingReason) {
        guard let snapshot = try? BrewMDMDaemonStatusSnapshot.notConverging(
            reason: reason
        ) else {
            preconditionFailure("closed non-convergence snapshot must be valid")
        }
        statusUpdater.update(snapshot)
    }
}
