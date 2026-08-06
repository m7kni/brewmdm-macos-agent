import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation

package struct HomebrewAuthoritativePackageState: Equatable, Sendable {
    package struct Entry: Equatable, Sendable {
        package let reference: HomebrewPackageReferenceV1
        package let contentDigest: Data
        package let isOutdated: Bool

        package init(
            reference: HomebrewPackageReferenceV1,
            contentDigest: Data,
            isOutdated: Bool = false
        ) {
            self.reference = reference
            self.contentDigest = contentDigest
            self.isOutdated = isOutdated
        }
    }

    package let entries: [Entry]
    package let digest: Data

    package init(entries: [Entry]) throws {
        let references = try canonicalizeHomebrewPackageReferencesV1(
            entries.map(\.reference)
        )
        let entriesByReference = Dictionary(
            uniqueKeysWithValues: entries.map { (StateKey($0.reference), $0) }
        )
        let canonicalEntries = try references.map { reference in
            guard let entry = entriesByReference[StateKey(reference)],
                  entry.contentDigest.count
                    == Int(HomebrewContainmentReportV1Limits.digestBytes)
            else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            return entry
        }
        self.entries = canonicalEntries
        digest = try Self.hash(canonicalEntries)
    }

    private static func hash(_ entries: [Entry]) throws -> Data {
        var bytes = Data()
        for frame in [Data("brewmdm.homebrew-authoritative-state/v1".utf8)]
            + entries.flatMap({ entry in
                [
                    Data(entry.reference.kind.rawValue.utf8),
                    Data(entry.reference.identity.utf8),
                    entry.contentDigest,
                ]
            })
        {
            try appendFrame(frame, to: &bytes)
        }
        return Data(SHA256.hash(data: bytes))
    }

    private static func appendFrame(_ frame: Data, to output: inout Data) throws {
        var remainingLength = frame.count
        var encodedLength = Data(
            repeating: 0,
            count: Int(HomebrewContainmentReportV1Limits.frameLengthBytes)
        )
        for index in encodedLength.indices.reversed() {
            encodedLength[index] = UInt8(truncatingIfNeeded: remainingLength)
            remainingLength >>= UInt8.bitWidth
        }
        guard remainingLength == 0 else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        output.append(encodedLength)
        output.append(frame)
    }
}

package protocol HomebrewDependencyPlanPredicting: Sendable {
    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2
}

package protocol HomebrewAuthoritativeStateCollecting: Sendable {
    func collect() async throws -> HomebrewAuthoritativePackageState
}

package protocol HomebrewFixedOperationExecuting: Sendable {
    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws
}

package protocol HomebrewContainmentReportSinking: Sendable {
    func submit(_ report: HomebrewContainmentReportV1) async throws
}

package struct HomebrewContainmentReportSink: HomebrewContainmentReportSinking,
    Sendable
{
    private let submitReport: @Sendable (HomebrewContainmentReportV1) async throws -> Void

    package init(
        submit: @escaping @Sendable (HomebrewContainmentReportV1) async throws -> Void
    ) {
        submitReport = submit
    }

    package func submit(_ report: HomebrewContainmentReportV1) async throws {
        try await submitReport(report)
    }
}

package protocol HomebrewPolicyEnforcementContextProviding: Sendable {
    func enforcementContext() async throws -> PolicyEnforcementContext
}

package struct HomebrewPolicyEnforcementContextProvider:
    HomebrewPolicyEnforcementContextProviding, Sendable
{
    private let provide: @Sendable () async throws -> PolicyEnforcementContext

    package init(
        provide: @escaping @Sendable () async throws -> PolicyEnforcementContext
    ) {
        self.provide = provide
    }

    package func enforcementContext() async throws -> PolicyEnforcementContext {
        try await provide()
    }
}

package struct HomebrewContainmentExecutionResult: Equatable, Sendable {
    package let outcome: HomebrewContainmentOutcomeV1
    package let report: HomebrewContainmentReportV1?
    package let reportDeliveryPending: Bool

    package init(
        outcome: HomebrewContainmentOutcomeV1,
        report: HomebrewContainmentReportV1?,
        reportDeliveryPending: Bool = false
    ) {
        self.outcome = outcome
        self.report = report
        self.reportDeliveryPending = reportDeliveryPending
    }
}

package enum HomebrewContainmentOperation: Equatable, Sendable {
    case install
    case upgrade
    case uninstall

    fileprivate var protocolOperation: HomebrewPolicyOperationV1 {
        switch self {
        case .install: .install
        case .upgrade: .upgrade
        case .uninstall: .uninstall
        }
    }
}

package enum HomebrewContainmentCoordinatorError: Error, Equatable, Sendable {
    case invalidState
    case operationInProgress
}

package actor HomebrewContainmentCoordinator:
    HomebrewContainmentScheduledOperationRunning
{
    private var isOperationInProgress = false
    private var activeRemoteOperation: HomebrewContainmentRemoteOperation?
    private var activeRemoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    private var isRemoteStartAccepted = false
    private let policyProvider: any HomebrewPolicyEnforcementContextProviding
    private let predictor: any HomebrewDependencyPlanPredicting
    private let stateCollector: any HomebrewAuthoritativeStateCollecting
    private let executor: any HomebrewFixedOperationExecuting
    private let reportSink: any HomebrewContainmentReportSinking
    private let reportLatch: any HomebrewContainmentReportLatching

    package init(
        policyProvider: any HomebrewPolicyEnforcementContextProviding,
        predictor: any HomebrewDependencyPlanPredicting,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        executor: any HomebrewFixedOperationExecuting,
        reportSink: any HomebrewContainmentReportSinking,
        reportLatch: any HomebrewContainmentReportLatching =
            VolatileHomebrewContainmentReportLatch()
    ) {
        self.policyProvider = policyProvider
        self.predictor = predictor
        self.stateCollector = stateCollector
        self.executor = executor
        self.reportSink = reportSink
        self.reportLatch = reportLatch
    }

    package func execute(
        executionID: UUID,
        operation requestedOperation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewContainmentExecutionResult {
        try await execute(
            executionID: executionID,
            operation: requestedOperation,
            target: target,
            scheduledReconciliation: false
        )
    }

    package func executeScheduled(
        executionID: UUID,
        operation requestedOperation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewContainmentExecutionResult {
        try await execute(
            executionID: executionID,
            operation: requestedOperation,
            target: target,
            scheduledReconciliation: true
        )
    }

    package func executeRemote(
        _ remoteOperation: HomebrewContainmentRemoteOperation,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult {
        guard activeRemoteOperation == nil, activeRemoteCommitter == nil else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        activeRemoteOperation = remoteOperation
        activeRemoteCommitter = committer
        defer {
            activeRemoteOperation = nil
            activeRemoteCommitter = nil
            isRemoteStartAccepted = false
        }
        return try await execute(
            executionID: remoteOperation.operationID,
            operation: remoteOperation.operation,
            target: remoteOperation.target,
            scheduledReconciliation: false
        )
    }

    private func execute(
        executionID: UUID,
        operation requestedOperation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1,
        scheduledReconciliation: Bool
    ) async throws -> HomebrewContainmentExecutionResult {
        guard !isOperationInProgress else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        isOperationInProgress = true
        defer { isOperationInProgress = false }

        if let pendingResult = try await flushPendingReportWithoutLease() {
            return pendingResult
        }

        let operation = requestedOperation.protocolOperation
        var policy: PolicyEnforcementContext
        do {
            policy = try await policyProvider.enforcementContext()
        } catch {
            if activeRemoteOperation != nil {
                return try await persistRemotePrelaunchFailure(
                    .policyUnavailableOrChanged,
                    outcome: .policyUnavailableOrCorrupt
                )
            }
            return HomebrewContainmentExecutionResult(
                outcome: .policyUnavailableOrCorrupt,
                report: nil
            )
        }
        guard remotePolicyMatches(policy) else {
            return try await persistRemotePrelaunchFailure(
                .policyUnavailableOrChanged,
                outcome: .policyUnavailableOrCorrupt
            )
        }
        let preState: HomebrewAuthoritativePackageState
        do {
            preState = try await stateCollector.collect()
        } catch {
            if activeRemoteOperation != nil {
                return try await persistRemotePrelaunchFailure(
                    .authoritativeStateUnavailable,
                    outcome: .containmentUnknown
                )
            }
            throw error
        }

        let targetOnlyReferences = try canonicalizeHomebrewPackageReferencesV1([target])
        let targetOnlyPlanDigest = try hashHomebrewDependencyPlanV2(
            operation: operation,
            target: target,
            references: targetOnlyReferences
        )
        guard operationIsAuthorized(
            requestedOperation,
            target: target,
            policy: policy,
            state: preState,
            scheduledReconciliation: scheduledReconciliation
        ) else {
            return try await record(
                outcome: .targetDenied,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: targetOnlyPlanDigest,
                preState: preState
            )
        }

        let plan: HomebrewDependencyPlanV2
        do {
            let predicted = try await predictor.predict(operation: operation, target: target)
            let canonical = try canonicalizeHomebrewPackageReferencesV1(predicted.references)
            guard predicted.operation == operation,
                  predicted.target == target,
                  predicted.references == canonical
            else {
                return try await record(
                    outcome: .predictionUnavailableOrAmbiguous,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: targetOnlyPlanDigest,
                    preState: preState
                )
            }
            _ = try buildHomebrewDependencyPlanBytesV2(
                operation: predicted.operation,
                target: predicted.target,
                references: predicted.references
            )
            plan = predicted
        } catch {
            return try await record(
                outcome: .predictionUnavailableOrAmbiguous,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: targetOnlyPlanDigest,
                preState: preState
            )
        }

        let planDigest = try hashHomebrewDependencyPlanV2(
            operation: plan.operation,
            target: plan.target,
            references: plan.references
        )
        guard planIsAuthorized(
            plan,
            requestedOperation: requestedOperation,
            policy: policy,
            state: preState,
            scheduledReconciliation: scheduledReconciliation
        ) else {
            return try await record(
                outcome: .predictedMemberDenied,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState
            )
        }

        let immediatePreState: HomebrewAuthoritativePackageState
        do {
            immediatePreState = try await stateCollector.collect()
        } catch {
            if activeRemoteOperation != nil {
                return try await persistRemotePrelaunchFailure(
                    .authoritativeStateUnavailable,
                    outcome: .containmentUnknown
                )
            }
            throw error
        }
        guard immediatePreState == preState else {
            return try await record(
                outcome: .preStateChanged,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState
            )
        }

        do {
            policy = try await policyProvider.enforcementContext()
        } catch {
            if activeRemoteOperation != nil {
                return try await persistRemotePrelaunchFailure(
                    .policyUnavailableOrChanged,
                    outcome: .policyUnavailableOrCorrupt
                )
            }
            return HomebrewContainmentExecutionResult(
                outcome: .policyUnavailableOrCorrupt,
                report: nil
            )
        }
        guard remotePolicyMatches(policy) else {
            return try await persistRemotePrelaunchFailure(
                .policyUnavailableOrChanged,
                outcome: .policyUnavailableOrCorrupt
            )
        }
        guard planIsAuthorized(
            plan,
            requestedOperation: requestedOperation,
            policy: policy,
            state: immediatePreState,
            scheduledReconciliation: scheduledReconciliation
        ) else {
            return try await record(
                outcome: .predictedMemberDenied,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState
            )
        }

        if let remoteOperation = activeRemoteOperation,
           let activeRemoteCommitter
        {
            try await activeRemoteCommitter.acceptStart(
                HomebrewContainmentRemoteStartContext(
                    operationID: remoteOperation.operationID,
                    deliveryAttemptID: remoteOperation.deliveryAttemptID,
                    canonicalOfferDigest: remoteOperation.canonicalOfferDigest,
                    operation: remoteOperation.operation,
                    target: remoteOperation.target,
                    policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy),
                    preStateDigest: immediatePreState.digest
                )
            )
            isRemoteStartAccepted = true
            let postStartState: HomebrewAuthoritativePackageState
            do {
                postStartState = try await stateCollector.collect()
            } catch {
                return try await persistRemoteTerminalFailure(
                    .authoritativeStateUnavailable
                )
            }
            guard postStartState == immediatePreState else {
                return try await record(
                    outcome: .preStateChanged,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState
                )
            }
            do {
                policy = try await policyProvider.enforcementContext()
            } catch {
                return try await persistRemoteTerminalFailure(
                    .policyUnavailableOrChanged
                )
            }
            guard remotePolicyMatches(policy), planIsAuthorized(
                plan,
                requestedOperation: requestedOperation,
                policy: policy,
                state: postStartState,
                scheduledReconciliation: false
            ) else {
                return try await record(
                    outcome: .predictedMemberDenied,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState
                )
            }
        }

        let reservedReport: HomebrewContainmentReportV1
        do {
            reservedReport = try makeReport(
                outcome: .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState
            )
            try reportLatch.retain(reservedReport)
        } catch {
            if isRemoteStartAccepted {
                return try await persistRemoteTerminalFailure(
                    .reportConstructionOrReservationUnavailable
                )
            }
            throw error
        }

        let executionSucceeded: Bool
        do {
            try await executor.execute(operation: operation, target: target)
            executionSucceeded = true
        } catch {
            executionSucceeded = false
        }

        let postState: HomebrewAuthoritativePackageState
        do {
            postState = try await stateCollector.collect()
        } catch {
            return try await record(
                outcome: .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                reservedReport: reservedReport
            )
        }

        let actualChanges: [HomebrewStateChange]
        do {
            actualChanges = try Self.diff(preState: preState, postState: postState)
        } catch {
            return try await record(
                outcome: .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                postState: postState,
                reservedReport: reservedReport
            )
        }
        let predictedKeys = Set(plan.references.map(StateKey.init))
        let evaluatedChanges = actualChanges.map { change in
            HomebrewContainmentChangeV1(
                reference: change.reference,
                change: change.change,
                admission: admission(for: change.reference, using: policy) == .admitted
                    ? .admitted : .denied
            )
        }
        let unexpectedChanges = evaluatedChanges.filter {
            !predictedKeys.contains(StateKey($0.reference))
        }

        guard UInt64(unexpectedChanges.count)
            <= HomebrewContainmentReportV1Limits.unexpectedChanges
        else {
            return try await record(
                outcome: .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                postState: postState,
                reservedReport: reservedReport
            )
        }

        let outcome: HomebrewContainmentOutcomeV1
        let targetPostconditionSatisfied = (!scheduledReconciliation
            && activeRemoteOperation == nil) || Self.targetPostconditionSatisfied(
                operation: operation,
                target: target,
                preState: preState,
                postState: postState
            )
        if unexpectedChanges.contains(where: { $0.admission == .denied }) {
            outcome = .containmentBreach
        } else if executionSucceeded, targetPostconditionSatisfied,
                  !unexpectedChanges.isEmpty
        {
            outcome = .executedWithAdmittedDivergence
        } else if executionSucceeded, targetPostconditionSatisfied {
            outcome = .executedContained
        } else {
            outcome = .executionFailedContained
        }

        return try await record(
            outcome: outcome,
            executionID: executionID,
            operation: operation,
            target: target,
            policy: policy,
            planDigest: planDigest,
            preState: preState,
            postState: postState,
            unexpectedChanges: unexpectedChanges,
            reservedReport: reservedReport
        )
    }

    package func flushPendingReport() async throws -> HomebrewContainmentExecutionResult? {
        guard !isOperationInProgress else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        isOperationInProgress = true
        defer { isOperationInProgress = false }
        return try await flushPendingReportWithoutLease()
    }

    private func flushPendingReportWithoutLease()
        async throws -> HomebrewContainmentExecutionResult?
    {
        guard let pendingReport = try reportLatch.pendingReport() else { return nil }
        let pendingResult = HomebrewContainmentExecutionResult(
            outcome: pendingReport.outcome,
            report: pendingReport,
            reportDeliveryPending: true
        )
        do {
            try await reportSink.submit(pendingReport)
        } catch {
            return pendingResult
        }
        try reportLatch.clear(pendingReport)
        return nil
    }

    private func admission(
        for reference: HomebrewPackageReferenceV1,
        using policy: PolicyEnforcementContext
    ) -> PolicyPackageAdmissionV2 {
        let kind: PolicyPackageKindV2
        switch reference.kind {
        case .formula:
            kind = .formula
        case .cask:
            kind = .cask
        }
        return policy.evaluator.admission(
            for: PolicyPackageEvaluationInputV2(
                kind: kind,
                identity: reference.identity,
                isLocalPath: false
            )
        )
    }

    private func operationIsAuthorized(
        _ operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext,
        state: HomebrewAuthoritativePackageState,
        scheduledReconciliation: Bool
    ) -> Bool {
        guard scheduledReconciliation else {
            guard admission(for: target, using: policy) == .admitted else {
                return false
            }
            if operation == .upgrade {
                return target.kind == .formula
                    && state.entries.first(where: { $0.reference == target })?.isOutdated == true
            }
            return true
        }
        let formulae = state.entries.compactMap {
            $0.reference.kind == .formula ? $0.reference.identity : nil
        }
        let casks = state.entries.compactMap {
            $0.reference.kind == .cask ? $0.reference.identity : nil
        }
        guard case .evaluated(let evaluation) = policy.evaluator.evaluate(
            PolicyEvaluationInputV2(
                formulae: formulae,
                casks: casks,
                requestedFormulae: [],
                requestedCasks: [],
                containsLocalPathInstall: false
            )
        ) else { return false }
        switch (operation, target.kind) {
        case (.install, .formula):
            return evaluation.missingRequiredFormulae.contains(target.identity)
        case (.install, .cask):
            return false
        case (.upgrade, _):
            return false
        case (.uninstall, .formula):
            return evaluation.prohibitedFormulae.contains(target.identity)
        case (.uninstall, .cask):
            return evaluation.prohibitedCasks.contains(target.identity)
        }
    }

    private func planIsAuthorized(
        _ plan: HomebrewDependencyPlanV2,
        requestedOperation: HomebrewContainmentOperation,
        policy: PolicyEnforcementContext,
        state: HomebrewAuthoritativePackageState,
        scheduledReconciliation: Bool
    ) -> Bool {
        if scheduledReconciliation {
            guard operationIsAuthorized(
                requestedOperation,
                target: plan.target,
                policy: policy,
                state: state,
                scheduledReconciliation: true
            ) else { return false }
            if requestedOperation == .uninstall {
                return plan.references == [plan.target]
            }
        }
        return plan.references.allSatisfy {
            admission(for: $0, using: policy) == .admitted
        }
    }

    private static func targetPostconditionSatisfied(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState
    ) -> Bool {
        let preEntry = preState.entries.first { $0.reference == target }
        let postEntry = postState.entries.first { $0.reference == target }
        switch operation {
        case .install:
            return postEntry != nil
        case .uninstall:
            return postEntry == nil
        case .upgrade:
            return target.kind == .formula
                && preEntry?.isOutdated == true
                && postEntry?.isOutdated == false
                && preEntry?.contentDigest != postEntry?.contentDigest
        }
    }

    private func record(
        outcome: HomebrewContainmentOutcomeV1,
        executionID: UUID,
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext,
        planDigest: Data,
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState? = nil,
        unexpectedChanges: [HomebrewContainmentChangeV1] = [],
        reservedReport: HomebrewContainmentReportV1? = nil
    ) async throws -> HomebrewContainmentExecutionResult {
        let report: HomebrewContainmentReportV1
        do {
            report = try makeReport(
                outcome: outcome,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                postState: postState,
                unexpectedChanges: unexpectedChanges
            )
        } catch {
            if isRemoteStartAccepted {
                return try await persistRemoteTerminalFailure(
                    .reportConstructionOrReservationUnavailable
                )
            }
            throw error
        }
        if let reservedReport {
            if report != reservedReport {
                do {
                    try reportLatch.replace(reservedReport, with: report)
                } catch {
                    if isRemoteStartAccepted {
                        _ = try await persistRemoteTerminalFailure(
                            .reportConstructionOrReservationUnavailable
                        )
                    }
                    return HomebrewContainmentExecutionResult(
                        outcome: reservedReport.outcome,
                        report: reservedReport,
                        reportDeliveryPending: true
                    )
                }
            }
        } else {
            do {
                try reportLatch.retain(report)
            } catch {
                if isRemoteStartAccepted {
                    return try await persistRemoteTerminalFailure(
                        .reportConstructionOrReservationUnavailable
                    )
                }
                throw error
            }
        }
        let pendingResult = HomebrewContainmentExecutionResult(
            outcome: outcome,
            report: report,
            reportDeliveryPending: true
        )
        do {
            if let activeRemoteCommitter {
                try await activeRemoteCommitter.persistTerminalDecision(
                    .report(
                        report,
                        canonicalDigest: try canonicalHomebrewContainmentReportDigest(report)
                    )
                )
            }
            try await reportSink.submit(report)
        } catch {
            return pendingResult
        }
        try reportLatch.clear(report)
        return HomebrewContainmentExecutionResult(outcome: outcome, report: report)
    }

    private func persistRemoteTerminalFailure(
        _ failure: HomebrewContainmentRemoteTerminalFailure
    ) async throws -> HomebrewContainmentExecutionResult {
        guard let operation = activeRemoteOperation,
              let committer = activeRemoteCommitter
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        try await committer.persistTerminalDecision(.failure(
            HomebrewContainmentRemoteTerminalFailureContext(
                operationID: operation.operationID,
                deliveryAttemptID: operation.deliveryAttemptID,
                canonicalOfferDigest: operation.canonicalOfferDigest,
                failure: failure
            )
        ))
        return HomebrewContainmentExecutionResult(
            outcome: .containmentUnknown,
            report: nil
        )
    }

    private func persistRemotePrelaunchFailure(
        _ failure: HomebrewContainmentRemotePrelaunchFailure,
        outcome: HomebrewContainmentOutcomeV1
    ) async throws -> HomebrewContainmentExecutionResult {
        guard let operation = activeRemoteOperation,
              let committer = activeRemoteCommitter
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        try await committer.persistPrelaunchFailure(
            HomebrewContainmentRemotePrelaunchFailureContext(
                operationID: operation.operationID,
                deliveryAttemptID: operation.deliveryAttemptID,
                canonicalOfferDigest: operation.canonicalOfferDigest,
                failure: failure
            )
        )
        return HomebrewContainmentExecutionResult(outcome: outcome, report: nil)
    }

    private func remotePolicyMatches(_ policy: PolicyEnforcementContext) -> Bool {
        guard let activeRemoteOperation else { return true }
        return HomebrewContainmentRemotePolicyIdentity(policy)
            == activeRemoteOperation.policyIdentity
    }

    private func makeReport(
        outcome: HomebrewContainmentOutcomeV1,
        executionID: UUID,
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext,
        planDigest: Data,
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState? = nil,
        unexpectedChanges: [HomebrewContainmentChangeV1] = []
    ) throws -> HomebrewContainmentReportV1 {
        let report = HomebrewContainmentReportV1(
            executionId: executionID.uuidString.lowercased(),
            operation: operation,
            target: target,
            effectiveRevision: policy.effectiveRevision,
            authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest,
            planDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(planDigest),
            preStateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                preState.digest
            ),
            postStateDigest: outcome == .containmentUnknown ? nil : postState.map {
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL($0.digest)
            },
            outcome: outcome,
            unexpectedChanges: try canonicalizeHomebrewContainmentChangesV1(
                unexpectedChanges
            )
        )
        _ = try buildHomebrewContainmentReportBytesV1(report)
        return report
    }

    private static func diff(
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState
    ) throws -> [HomebrewStateChange] {
        let before = Dictionary(
            uniqueKeysWithValues: preState.entries.map { (StateKey($0.reference), $0) }
        )
        let after = Dictionary(
            uniqueKeysWithValues: postState.entries.map { (StateKey($0.reference), $0) }
        )
        let referencesByKey = Dictionary(
            (preState.entries + postState.entries).map {
                (StateKey($0.reference), $0.reference)
            },
            uniquingKeysWith: { current, _ in current }
        )
        let canonicalReferences = try canonicalizeHomebrewPackageReferencesV1(
            Array(referencesByKey.values)
        )
        return canonicalReferences.compactMap { reference -> HomebrewStateChange? in
            let key = StateKey(reference)
            switch (before[key], after[key]) {
            case (nil, .some):
                return HomebrewStateChange(reference: reference, change: .added)
            case (.some, nil):
                return HomebrewStateChange(reference: reference, change: .removed)
            case (.some(let old), .some(let new)) where old.contentDigest != new.contentDigest:
                return HomebrewStateChange(reference: reference, change: .changed)
            default:
                return nil
            }
        }
    }
}

private struct StateKey: Hashable, Sendable {
    let kind: String
    let identity: String

    init(_ reference: HomebrewPackageReferenceV1) {
        kind = reference.kind.rawValue
        identity = reference.identity
    }
}

private struct HomebrewStateChange: Sendable {
    let reference: HomebrewPackageReferenceV1
    let change: HomebrewContainmentChangeKindV1
}
