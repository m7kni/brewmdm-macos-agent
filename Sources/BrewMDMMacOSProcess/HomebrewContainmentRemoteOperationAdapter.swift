import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation

package struct HomebrewContainmentRemotePolicyIdentity: Equatable, Sendable {
    package let effectiveRevision: UInt64
    package let authenticatedEnvelopeDigest: String

    package init(effectiveRevision: UInt64, authenticatedEnvelopeDigest: String) {
        self.effectiveRevision = effectiveRevision
        self.authenticatedEnvelopeDigest = authenticatedEnvelopeDigest
    }

    init(_ context: PolicyEnforcementContext) {
        effectiveRevision = context.effectiveRevision
        authenticatedEnvelopeDigest = context.authenticatedEnvelopeDigest
    }
}

package struct HomebrewContainmentRemoteTargetBinding: Equatable, Sendable {
    package let endpointID: String
    package let deviceKeyID: String
    package let deviceKeyFingerprint: String
    package let authorityVersion: UInt64

    package init(
        endpointID: String,
        deviceKeyID: String,
        deviceKeyFingerprint: String,
        authorityVersion: UInt64
    ) {
        self.endpointID = endpointID
        self.deviceKeyID = deviceKeyID
        self.deviceKeyFingerprint = deviceKeyFingerprint
        self.authorityVersion = authorityVersion
    }
}

package struct HomebrewContainmentRemoteOperation: Equatable, Sendable {
    package let operationID: UUID
    package let deliveryAttemptID: UUID
    package let canonicalOfferDigest: Data
    package let operation: HomebrewContainmentOperation
    package let target: HomebrewPackageReferenceV1
    package let caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
    package let targetBinding: HomebrewContainmentRemoteTargetBinding
    package let policyIdentity: HomebrewContainmentRemotePolicyIdentity
    package let leaseExpiresAt: UInt64?

    package init(
        operationID: UUID,
        deliveryAttemptID: UUID,
        canonicalOfferDigest: Data,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1? = nil,
        targetBinding: HomebrewContainmentRemoteTargetBinding,
        policyIdentity: HomebrewContainmentRemotePolicyIdentity,
        leaseExpiresAt: UInt64? = nil
    ) {
        self.operationID = operationID
        self.deliveryAttemptID = deliveryAttemptID
        self.canonicalOfferDigest = canonicalOfferDigest
        self.operation = operation
        self.target = target
        self.caskUpgradePolicy = caskUpgradePolicy
        self.targetBinding = targetBinding
        self.policyIdentity = policyIdentity
        self.leaseExpiresAt = leaseExpiresAt
    }
}

package struct HomebrewContainmentRemoteStartContext: Equatable, Sendable {
    package let operationID: UUID
    package let deliveryAttemptID: UUID
    package let canonicalOfferDigest: Data
    package let operation: HomebrewContainmentOperation
    package let target: HomebrewPackageReferenceV1
    package let policyIdentity: HomebrewContainmentRemotePolicyIdentity
    package let preStateDigest: Data
    package let recoveryContext: HomebrewContainmentRemoteRecoveryContext?

    package init(
        operationID: UUID,
        deliveryAttemptID: UUID,
        canonicalOfferDigest: Data,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1,
        policyIdentity: HomebrewContainmentRemotePolicyIdentity,
        preStateDigest: Data,
        recoveryContext: HomebrewContainmentRemoteRecoveryContext? = nil
    ) {
        self.operationID = operationID
        self.deliveryAttemptID = deliveryAttemptID
        self.canonicalOfferDigest = canonicalOfferDigest
        self.operation = operation
        self.target = target
        self.policyIdentity = policyIdentity
        self.preStateDigest = preStateDigest
        self.recoveryContext = recoveryContext
    }
}

package enum HomebrewContainmentRemoteJournalPhase: Equatable, Sendable {
    case received
    case preflightAccepted
    case startAccepted
    case terminal
}

package struct HomebrewContainmentRemoteJournalAuthority: Equatable, Sendable {
    package let operationID: UUID
    package let deliveryAttemptID: UUID
    package let canonicalOfferDigest: Data
    package let phase: HomebrewContainmentRemoteJournalPhase
    package let hasPendingStart: Bool

    package init(
        operationID: UUID,
        deliveryAttemptID: UUID,
        canonicalOfferDigest: Data,
        phase: HomebrewContainmentRemoteJournalPhase,
        hasPendingStart: Bool = false
    ) {
        self.operationID = operationID
        self.deliveryAttemptID = deliveryAttemptID
        self.canonicalOfferDigest = canonicalOfferDigest
        self.phase = phase
        self.hasPendingStart = hasPendingStart
    }
}

package enum HomebrewContainmentRemotePendingReportRecovery: Equatable, Sendable {
    case remoteDecisionDurablyCommittedOrReplayed
    case unavailableOrCorrupt
}

package enum HomebrewContainmentRemotePrelaunchFailure: Equatable, Sendable {
    case targetAuthorityChanged
    case policyRefreshUnavailable
    case policyChanged
    case policyUnavailableOrChanged
    case authoritativeStateUnavailable
    /// The control plane refused mirror admission (protocol batch 2026-11-29).
    case mirrorAdmissionRefused
    /// No mirror admission answer could be obtained.
    case mirrorAdmissionUnavailable
}

package enum HomebrewContainmentRemoteTerminalFailure: Equatable, Sendable {
    case targetAuthorityChanged
    case authoritativeStateUnavailable
    case policyUnavailableOrChanged
    case reportConstructionOrReservationUnavailable
}

package struct HomebrewContainmentRemotePrelaunchFailureContext: Equatable, Sendable {
    package let operationID: UUID
    package let deliveryAttemptID: UUID
    package let canonicalOfferDigest: Data
    package let failure: HomebrewContainmentRemotePrelaunchFailure
}

package struct HomebrewContainmentRemoteTerminalFailureContext: Equatable, Sendable {
    package let operationID: UUID
    package let deliveryAttemptID: UUID
    package let canonicalOfferDigest: Data
    package let failure: HomebrewContainmentRemoteTerminalFailure
}

package enum HomebrewContainmentRemoteTerminalDecision: Equatable, Sendable {
    case report(HomebrewContainmentReportV1, canonicalDigest: Data)
    case failure(HomebrewContainmentRemoteTerminalFailureContext)
    case pendingUpgradeStartInvalidated(HomebrewContainmentRemoteOperation)
}

package protocol HomebrewContainmentRemoteExecutionCommitting: Sendable {
    func journalAuthority(
        for operationID: UUID
    ) async throws -> HomebrewContainmentRemoteJournalAuthority
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) async throws -> HomebrewContainmentRemotePendingReportRecovery
    func recoverStartAccepted(
        for operationID: UUID
    ) async throws -> HomebrewContainmentRemoteRecoveryContext
    func recoverInterruptedOutputCapture() async throws -> HomebrewOperationOutputCapture?
    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) async throws
    func replayExpiredStart(for operation: HomebrewContainmentRemoteOperation) async throws -> Bool
  func beginOutputCapture() async throws
    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) async throws
    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) async throws
    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) async throws
  func persistOutputCapture(_ capture: HomebrewOperationOutputCapture) async throws
  func deliverPendingOutput() async throws
    func deliverPendingResult() async throws
    func acceptedStartTimestamp(for operationID: UUID) async -> UInt64?
    func discardExpiredUnstartedOffer(
        operationID: UUID,
        deliveryAttemptID: UUID,
        canonicalOfferDigest: Data
    ) async throws
}

extension HomebrewContainmentRemoteExecutionCommitting {
  package func recoverStartAccepted(
        for operationID: UUID
    ) async throws -> HomebrewContainmentRemoteRecoveryContext {
        throw HomebrewRemoteOperationJournalError.unavailable
    }

  package func recoverInterruptedOutputCapture() async throws -> HomebrewOperationOutputCapture? {
    nil
  }

    package func replayExpiredStart(for operation: HomebrewContainmentRemoteOperation) async throws -> Bool {
        false
    }

    // Test-only committers may model an already acknowledged result boundary.
    // The concrete disk committer always overrides this with exact replay.
  package func deliverPendingResult() async throws {}

  package func beginOutputCapture() async throws {}
  package func persistOutputCapture(_ capture: HomebrewOperationOutputCapture) async throws {}
  package func deliverPendingOutput() async throws {}
  package func acceptedStartTimestamp(for operationID: UUID) async -> UInt64? { nil }
  package func discardExpiredUnstartedOffer(
      operationID: UUID,
      deliveryAttemptID: UUID,
      canonicalOfferDigest: Data
  ) async throws {}
}

package protocol HomebrewContainmentRemoteTargetBindingProviding: Sendable {
    func currentTargetBinding() async throws -> HomebrewContainmentRemoteTargetBinding
}

package protocol HomebrewContainmentRemotePolicyRefreshing: Sendable {
    func refresh() async throws
}

package protocol HomebrewContainmentRemotePolicyIdentityProviding: Sendable {
    func currentPolicyIdentity() async throws -> HomebrewContainmentRemotePolicyIdentity
}

package protocol HomebrewContainmentRemoteOperationRunning: Sendable {
    func flushPendingReport(
        remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    ) async throws -> HomebrewContainmentExecutionResult?
    func executeRemote(
        _ operation: HomebrewContainmentRemoteOperation,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult
    func recoverRemoteStartAccepted(
        _ operation: HomebrewContainmentRemoteOperation,
        recoveryContext: HomebrewContainmentRemoteRecoveryContext,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult
}

extension HomebrewContainmentRemoteOperationRunning {
  package func recoverRemoteStartAccepted(
        _ operation: HomebrewContainmentRemoteOperation,
        recoveryContext: HomebrewContainmentRemoteRecoveryContext,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult {
        throw HomebrewContainmentCoordinatorError.invalidState
    }
}

package enum HomebrewContainmentRemoteOperationDisposition: Equatable, Sendable {
    case executed(HomebrewContainmentExecutionResult)
    case recoveredPendingReport
    case reportDeliveryPending(HomebrewContainmentExecutionResult)
    case reportRecoveryUnavailableOrCorrupt
    case terminalReplay
    case startOutcomeUnknown
    case journalAuthorityUnavailableOrCorrupt
    case targetAuthorityChanged
    case policyChanged
    case upgradeSafetyDeferred(retryAfterSeconds: UInt64, offerCleared: Bool)
}

package enum HomebrewContainmentRemoteOperationError: Error, Equatable, Sendable {
    case targetAuthorityChanged
}

package struct HomebrewContainmentRemoteOperationAdapter: Sendable {
    private let invocationGate: any HomebrewContainmentInvocationGating
    private let reportLatch: any HomebrewContainmentReportLatching
    private let targetBindingProvider: any HomebrewContainmentRemoteTargetBindingProviding
    private let policyRefresher: any HomebrewContainmentRemotePolicyRefreshing
    private let policyIdentityProvider: any HomebrewContainmentRemotePolicyIdentityProviding
    private let runner: any HomebrewContainmentRemoteOperationRunning
    private let committer: any HomebrewContainmentRemoteExecutionCommitting
    private let upgradeSafetyGate: (any HomebrewUpgradeSafetyGating)?
    private let upgradeSafetyPolicyProvider: (any HomebrewPolicyEnforcementContextProviding)?

    package init(
        invocationGate: any HomebrewContainmentInvocationGating,
        reportLatch: any HomebrewContainmentReportLatching,
        targetBindingProvider: any HomebrewContainmentRemoteTargetBindingProviding,
        policyRefresher: any HomebrewContainmentRemotePolicyRefreshing,
        policyIdentityProvider: any HomebrewContainmentRemotePolicyIdentityProviding,
        runner: any HomebrewContainmentRemoteOperationRunning,
        committer: any HomebrewContainmentRemoteExecutionCommitting,
        upgradeSafetyGate: (any HomebrewUpgradeSafetyGating)? = nil,
        upgradeSafetyPolicyProvider: (any HomebrewPolicyEnforcementContextProviding)? = nil
    ) {
        self.invocationGate = invocationGate
        self.reportLatch = reportLatch
        self.targetBindingProvider = targetBindingProvider
        self.policyRefresher = policyRefresher
        self.policyIdentityProvider = policyIdentityProvider
        self.runner = runner
        self.committer = committer
        self.upgradeSafetyGate = upgradeSafetyGate
        self.upgradeSafetyPolicyProvider = upgradeSafetyPolicyProvider
    }

    package func run(
        _ operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        let lease = try invocationGate.acquire()
        defer { lease.release() }

        let authority: HomebrewContainmentRemoteJournalAuthority
        do {
            authority = try await committer.journalAuthority(for: operation.operationID)
        } catch {
            return .journalAuthorityUnavailableOrCorrupt
        }
    guard
      operation.canonicalOfferDigest.count
                == Int(HomebrewContainmentReportV1Limits.digestBytes),
              authority.operationID == operation.operationID,
              authority.deliveryAttemptID == operation.deliveryAttemptID,
              authority.canonicalOfferDigest == operation.canonicalOfferDigest
        else { return .journalAuthorityUnavailableOrCorrupt }

        let pendingRecord: HomebrewContainmentRetainedReport?
        do {
            pendingRecord = try reportLatch.pendingRecord()
        } catch {
            return .reportRecoveryUnavailableOrCorrupt
        }
        if let pendingRecord {
            let pendingReport = pendingRecord.report
            guard let executionID = UUID(uuidString: pendingReport.executionId),
                  executionID.uuidString.lowercased() == pendingReport.executionId
            else {
                return .reportRecoveryUnavailableOrCorrupt
            }
            let remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
            switch pendingRecord.origin {
            case .localOrScheduled:
                // The journal holds only remote operations, so it cannot witness this report.
                remoteCommitter = nil
            case .remote(let operationID):
                // A historical record has no named origin. It still needs an
                // exact journal match for the execution named by the report.
                guard operationID == nil || operationID == executionID else {
                    return .reportRecoveryUnavailableOrCorrupt
                }
                do {
                    guard try await committer.recoverPendingReport(
                        executionID: executionID,
                        report: pendingReport,
                        canonicalDigest: try canonicalHomebrewContainmentReportDigest(pendingReport)
                    ) == .remoteDecisionDurablyCommittedOrReplayed else {
                        return .reportRecoveryUnavailableOrCorrupt
                    }
                    if let capture = try await committer.recoverInterruptedOutputCapture() {
                        try await committer.persistOutputCapture(capture)
                        try await committer.deliverPendingOutput()
                    }
                } catch {
                    return .reportRecoveryUnavailableOrCorrupt
                }
                remoteCommitter = committer
            }
            if let pending = try await runner.flushPendingReport(
                remoteCommitter: remoteCommitter
            ) {
                return .reportDeliveryPending(pending)
            }
            return authority.phase == .terminal
                ? .terminalReplay : .recoveredPendingReport
        }
        if authority.phase == .terminal {
      do { try await committer.deliverPendingResult() } catch {
        return .journalAuthorityUnavailableOrCorrupt
      }
            return .terminalReplay
        }
        if authority.phase == .startAccepted {
            return try await recoverAcceptedStart(operation)
        }
        if authority.hasPendingStart,
           let outcome = try await recoverExpiredUpgradeStart(operation)
        {
            return outcome
        }
        guard await targetBindingMatches(operation.targetBinding) else {
            return try await failPrelaunch(
                .targetAuthorityChanged,
                disposition: .targetAuthorityChanged,
                closureReason: .supersededOperationInvalidated,
                for: operation
            )
        }

        do {
            try await policyRefresher.refresh()
        } catch {
            try await persistPrelaunchFailure(.policyRefreshUnavailable, for: operation)
            return .policyChanged
        }
        let currentPolicyIdentity: HomebrewContainmentRemotePolicyIdentity
        do {
            currentPolicyIdentity = try await policyIdentityProvider.currentPolicyIdentity()
        } catch {
            return try await failPrelaunch(
                .policyChanged,
                disposition: .policyChanged,
                closureReason: .supersededPolicyChanged,
                for: operation
            )
        }
        guard currentPolicyIdentity == operation.policyIdentity else {
            return try await failPrelaunch(
                .policyChanged,
                disposition: .policyChanged,
                closureReason: .supersededPolicyChanged,
                for: operation
            )
        }

        guard await targetBindingMatches(operation.targetBinding) else {
            return try await failPrelaunch(
                .targetAuthorityChanged,
                disposition: .targetAuthorityChanged,
                closureReason: .supersededOperationInvalidated,
                for: operation
            )
        }

        return try await executeCheckedRemoteOperation(operation, authority: authority)
    }

    private func recoverExpiredUpgradeStart(
        _ operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition? {
        guard operation.operation == .upgrade, upgradeSafetyGate != nil else { return nil }
        guard let binding = try? await targetBindingProvider.currentTargetBinding() else {
            return .startOutcomeUnknown
        }
        guard binding == operation.targetBinding else {
            try await committer.persistTerminalDecision(.pendingUpgradeStartInvalidated(operation))
            return .targetAuthorityChanged
        }
        do {
            guard try await committer.replayExpiredStart(for: operation) else { return nil }
        } catch is HomebrewRemoteOperationClientError {
            // Neither a failed request nor lease expiry proves that start was refused.
            return .startOutcomeUnknown
        } catch {
            return .journalAuthorityUnavailableOrCorrupt
        }
        return try await recoverAcceptedStart(operation)
    }

    private func recoverAcceptedStart(
        _ operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        guard await targetBindingMatches(operation.targetBinding) else {
            try await persistTerminalFailure(.targetAuthorityChanged, for: operation)
            return .targetAuthorityChanged
        }
        do { try await policyRefresher.refresh() } catch {
            try await persistTerminalFailure(.policyUnavailableOrChanged, for: operation)
            return .policyChanged
        }
        guard (try? await policyIdentityProvider.currentPolicyIdentity()) == operation.policyIdentity,
              await targetBindingMatches(operation.targetBinding)
        else {
            try await persistTerminalFailure(.policyUnavailableOrChanged, for: operation)
            return .policyChanged
        }
        let recovery: HomebrewContainmentRemoteRecoveryContext
        do { recovery = try await committer.recoverStartAccepted(for: operation.operationID) } catch {
            return .journalAuthorityUnavailableOrCorrupt
        }
        return .executed(try await runner.recoverRemoteStartAccepted(
            operation, recoveryContext: recovery, committer: committer
        ))
    }

    private func executeCheckedRemoteOperation(
        _ operation: HomebrewContainmentRemoteOperation,
        authority: HomebrewContainmentRemoteJournalAuthority
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        let authorityCheckingCommitter = HomebrewContainmentRemoteAuthorityCheckingCommitter(
            targetBindingProvider: targetBindingProvider,
            expectedTargetBinding: operation.targetBinding,
            operationID: operation.operationID,
            deliveryAttemptID: operation.deliveryAttemptID,
            canonicalOfferDigest: operation.canonicalOfferDigest,
            downstream: committer
        )
        do {
            return .executed(
                try await runner.executeRemote(
                    operation,
                    committer: authorityCheckingCommitter
                )
            )
        } catch HomebrewContainmentCoordinatorError.upgradeSafetyDeferred(
            let retryAfterSeconds,
            let offerInvalidated
        ) {
            if offerInvalidated, authority.hasPendingStart,
               let outcome = try await recoverExpiredUpgradeStart(operation)
            {
                return outcome
            }
            var offerCleared = false
            if offerInvalidated, authority.phase == .received,
               let upgradeSafetyGate, await upgradeSafetyGate.expireUnstartedOffer(operation)
            {
                do {
                    try await committer.discardExpiredUnstartedOffer(
                        operationID: operation.operationID,
                        deliveryAttemptID: operation.deliveryAttemptID,
                        canonicalOfferDigest: operation.canonicalOfferDigest
                    )
                    offerCleared = true
                } catch {
                    offerCleared = false
                }
            }
            return .upgradeSafetyDeferred(
                retryAfterSeconds: retryAfterSeconds,
                offerCleared: offerCleared
            )
        }
    }

    private func failPrelaunch(
        _ failure: HomebrewContainmentRemotePrelaunchFailure,
        disposition: HomebrewContainmentRemoteOperationDisposition,
        closureReason: HomebrewUpgradeSafetyClosureReason,
        for operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        await closeUpgradeSafetyIfActive(for: operation, fallbackReason: closureReason)
        try await persistPrelaunchFailure(failure, for: operation)
        return disposition
    }

    private func closeUpgradeSafetyIfActive(
        for operation: HomebrewContainmentRemoteOperation,
        fallbackReason: HomebrewUpgradeSafetyClosureReason
    ) async {
        guard let upgradeSafetyGate else { return }
        let currentPolicy = try? await upgradeSafetyPolicyProvider?.enforcementContext()
        await upgradeSafetyGate.closeOfferIfActive(
            operation: operation,
            currentPolicy: currentPolicy,
            fallbackReason: fallbackReason
        )
    }

    private func persistPrelaunchFailure(
        _ failure: HomebrewContainmentRemotePrelaunchFailure,
        for operation: HomebrewContainmentRemoteOperation
    ) async throws {
        try await committer.persistPrelaunchFailure(
            HomebrewContainmentRemotePrelaunchFailureContext(
                operationID: operation.operationID,
                deliveryAttemptID: operation.deliveryAttemptID,
                canonicalOfferDigest: operation.canonicalOfferDigest,
                failure: failure
            )
        )
    }

    private func persistTerminalFailure(
        _ failure: HomebrewContainmentRemoteTerminalFailure,
        for operation: HomebrewContainmentRemoteOperation
    ) async throws {
    try await committer.persistTerminalDecision(
      .failure(
            HomebrewContainmentRemoteTerminalFailureContext(
                operationID: operation.operationID,
                deliveryAttemptID: operation.deliveryAttemptID,
                canonicalOfferDigest: operation.canonicalOfferDigest,
                failure: failure
            )
        ))
    }

    private func targetBindingMatches(
        _ expected: HomebrewContainmentRemoteTargetBinding
    ) async -> Bool {
        do {
            return try await targetBindingProvider.currentTargetBinding() == expected
        } catch {
            return false
        }
    }
}

private struct HomebrewContainmentRemoteAuthorityCheckingCommitter:
    HomebrewContainmentRemoteExecutionCommitting
{
    let targetBindingProvider: any HomebrewContainmentRemoteTargetBindingProviding
    let expectedTargetBinding: HomebrewContainmentRemoteTargetBinding
    let operationID: UUID
    let deliveryAttemptID: UUID
    let canonicalOfferDigest: Data
    let downstream: any HomebrewContainmentRemoteExecutionCommitting

    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) async throws {
        guard await targetBindingMatches() else {
            try await downstream.persistPrelaunchFailure(
                HomebrewContainmentRemotePrelaunchFailureContext(
                    operationID: context.operationID,
                    deliveryAttemptID: context.deliveryAttemptID,
                    canonicalOfferDigest: context.canonicalOfferDigest,
                    failure: .targetAuthorityChanged
                )
            )
            throw HomebrewContainmentRemoteOperationError.targetAuthorityChanged
        }
        try await downstream.acceptStart(context)
        guard await targetBindingMatches() else {
      try await downstream.persistTerminalDecision(
        .failure(
                HomebrewContainmentRemoteTerminalFailureContext(
                    operationID: context.operationID,
                    deliveryAttemptID: context.deliveryAttemptID,
                    canonicalOfferDigest: context.canonicalOfferDigest,
                    failure: .targetAuthorityChanged
                )
            ))
            throw HomebrewContainmentRemoteOperationError.targetAuthorityChanged
        }
    }

  func beginOutputCapture() async throws {
    guard await targetBindingMatches() else {
      // The coordinator has already retained its terminal report at this
      // boundary. It must journal that report before any failure disposition,
      // otherwise a durable latch can never be recovered and cleared.
      throw HomebrewContainmentRemoteOperationError.targetAuthorityChanged
    }
    try await downstream.beginOutputCapture()
  }

    func journalAuthority(
        for operationID: UUID
    ) async throws -> HomebrewContainmentRemoteJournalAuthority {
        let authority = try await downstream.journalAuthority(for: operationID)
        guard await targetBindingMatches() else {
      try await downstream.persistTerminalDecision(
        .failure(
                HomebrewContainmentRemoteTerminalFailureContext(
                    operationID: authority.operationID,
                    deliveryAttemptID: authority.deliveryAttemptID,
                    canonicalOfferDigest: authority.canonicalOfferDigest,
                    failure: .targetAuthorityChanged
                )
            ))
            throw HomebrewContainmentRemoteOperationError.targetAuthorityChanged
        }
        return authority
    }

    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) async throws -> HomebrewContainmentRemotePendingReportRecovery {
        try await downstream.recoverPendingReport(
            executionID: executionID,
            report: report,
            canonicalDigest: canonicalDigest
        )
    }

    func recoverStartAccepted(
        for operationID: UUID
    ) async throws -> HomebrewContainmentRemoteRecoveryContext {
        try await downstream.recoverStartAccepted(for: operationID)
    }

    func recoverInterruptedOutputCapture() async throws -> HomebrewOperationOutputCapture? {
        try await downstream.recoverInterruptedOutputCapture()
    }

    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) async throws {
        try await downstream.persistPrelaunchFailure(context)
    }

    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) async throws {
        try await downstream.persistTerminalDecision(decision)
    }

    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) async throws {
        try await downstream.persistReportDelivery(
            report: report,
            canonicalDigest: canonicalDigest
        )
    }

  func persistOutputCapture(_ capture: HomebrewOperationOutputCapture) async throws {
    try await downstream.persistOutputCapture(capture)
  }

  func deliverPendingOutput() async throws {
    try await downstream.deliverPendingOutput()
  }

    func deliverPendingResult() async throws {
        try await downstream.deliverPendingResult()
    }

    func acceptedStartTimestamp(for operationID: UUID) async -> UInt64? {
        await downstream.acceptedStartTimestamp(for: operationID)
    }

    func discardExpiredUnstartedOffer(
        operationID: UUID,
        deliveryAttemptID: UUID,
        canonicalOfferDigest: Data
    ) async throws {
        try await downstream.discardExpiredUnstartedOffer(
            operationID: operationID,
            deliveryAttemptID: deliveryAttemptID,
            canonicalOfferDigest: canonicalOfferDigest
        )
    }

    private func targetBindingMatches() async -> Bool {
        do {
            return try await targetBindingProvider.currentTargetBinding()
                == expectedTargetBinding
        } catch {
            return false
        }
    }
}

extension HomebrewContainmentCoordinator: HomebrewContainmentRemoteOperationRunning {}

package func canonicalHomebrewContainmentReportDigest(
    _ report: HomebrewContainmentReportV1
) throws -> Data {
    Data(SHA256.hash(data: try buildHomebrewContainmentReportBytesV1(report)))
}
