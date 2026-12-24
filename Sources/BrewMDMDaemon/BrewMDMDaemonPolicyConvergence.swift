import BrewMDMProtocol
import BrewMDMLogging
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation

package enum BrewMDMDaemonPolicyRefreshAttempt: Equatable, Sendable {
    case converged(policyAssigned: Bool)
    case retryableFailure(BrewMDMDaemonBlockingReason)
    case terminalFailure(BrewMDMDaemonBlockingReason)
    case terminalFailureWithCause(
        BrewMDMDaemonBlockingReason,
        BrewMDMEndpointLogCause
    )
    case cancelled
}

package enum BrewMDMDaemonPolicyConvergenceOutcome: Equatable, Sendable {
    case converged(policyAssigned: Bool)
    case notConverging
    case cancelled
}

package struct BrewMDMDaemonPolicyConvergence: Sendable {
    private let statusUpdater: any BrewMDMDaemonStatusUpdating
    private let logger: any BrewMDMEndpointLogging
    private let jitter: @Sendable (UInt64) -> UInt64
    private let sleep: @Sendable (UInt64) async throws -> Void

    package init(
        statusUpdater: any BrewMDMDaemonStatusUpdating,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger(),
        jitter: @escaping @Sendable (UInt64) -> UInt64 = { UInt64.random(in: 0 ... $0) },
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.statusUpdater = statusUpdater
        self.logger = logger
        self.jitter = jitter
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
            logger.record(.init(component: .daemon, event: .policyReconciliationAttempt))
            switch await attempt() {
            case .converged(let policyAssigned):
                logger.record(.init(
                    component: .daemon,
                    event: .policyConverged,
                    cause: policyAssigned ? nil : .noPolicyAssigned
                ))
                return .converged(policyAssigned: policyAssigned)
            case .cancelled:
                return .cancelled
            case .terminalFailure(let reason):
                recordTerminalFailure(reason: reason)
                return .notConverging
            case .terminalFailureWithCause(let reason, let cause):
                recordTerminalFailure(reason: reason, logCause: cause)
                return .notConverging
            case .retryableFailure(let reason):
                guard attemptIndex + 1 < maximumAttempts else {
                    recordTerminalFailure(reason: reason)
                    return .notConverging
                }
                do {
                    try await sleep(DaemonRetryDelay.seconds(retryDelay, maximum: maximumRetryDelay, draw: jitter))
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
        case .noPolicyAssigned:
            .converged(policyAssigned: false)
        case .authorityChanged:
            .retryableFailure(.policyAuthorityChanged)
        case .stateUnavailable:
            .terminalFailureWithCause(.policyTrustUnavailable, .stateUnavailable)
        case .responseRejected:
            .terminalFailureWithCause(.policyTrustUnavailable, .responseRejected)
        case .cancelled:
            .cancelled
        }
    }

    private func recordTerminalFailure(
        reason: BrewMDMDaemonBlockingReason,
        logCause: BrewMDMEndpointLogCause? = nil
    ) {
        let cause = logCause ?? Self.logCause(reason)
        logger.record(.init(
            component: .daemon,
            event: .policyReconciliationRefused,
            cause: cause
        ))
        logger.record(.init(component: .daemon, event: .convergenceBlocked, cause: cause))
        guard let snapshot = try? BrewMDMDaemonStatusSnapshot.notConverging(
            reason: reason
        ) else {
            preconditionFailure("closed non-convergence snapshot must be valid")
        }
        statusUpdater.update(snapshot)
    }

    private static func logCause(
        _ reason: BrewMDMDaemonBlockingReason
    ) -> BrewMDMEndpointLogCause {
        switch reason {
        case .policyTrustUnavailable: .policyTrustUnavailable
        case .policyAuthorityChanged: .policyAuthorityChanged
        case .inventoryPublicationUnavailable: .inventoryUnavailable
        case .reportDeliveryWaiting: .unclassified
        }
    }
}

/// Draw anew on each failure. Spread above the nominal delay until the
/// ceiling is reached, then use its upper fifth. A server floor always wins.
package enum DaemonRetryDelay {
    package static func seconds(
        _ base: UInt64,
        maximum: UInt64 = .max,
        minimum: UInt64 = 0,
        draw: @Sendable (UInt64) -> UInt64 = { UInt64.random(in: 0 ... $0) }
    ) -> UInt64 {
        if base >= maximum {
            let width = maximum / 5
            return max(minimum, maximum - min(draw(width), width))
        }
        let width = min(maximum - base, base / 4)
        return max(minimum, base + min(draw(width), width))
    }
}
