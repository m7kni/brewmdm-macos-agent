import BrewMDMPolicy
import BrewMDMProtocol
import Darwin
import Foundation

package protocol HomebrewContainmentScheduledPolicyEvaluating: Sendable {
    /// Establishes a policy context for this process invocation. Production
    /// composition obtains it only after a successful authenticated refresh,
    /// so an old cached policy cannot silently authorize a scheduled mutation.
    func prepare() async throws

    func evaluate(
        formulae: [String],
        casks: [String]
    ) async throws -> PolicyEvaluationResultV2
}

package actor HomebrewContainmentScheduledPolicyEvaluator:
    HomebrewContainmentScheduledPolicyEvaluating
{
    private let provider: any HomebrewPolicyEnforcementContextProviding
    private var context: PolicyEnforcementContext?

    package init(provider: any HomebrewPolicyEnforcementContextProviding) {
        self.provider = provider
    }

    package func prepare() async throws {
        guard context == nil else { return }
        context = try await provider.enforcementContext()
    }

    package func evaluate(
        formulae: [String],
        casks: [String]
    ) throws -> PolicyEvaluationResultV2 {
        guard let context else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        switch context.evaluator.evaluate(PolicyEvaluationInputV2(
            formulae: formulae,
            casks: casks,
            requestedFormulae: [],
            requestedCasks: [],
            containsLocalPathInstall: false
        )) {
        case .evaluated(let result):
            return result
        case .denied:
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }
}

package protocol HomebrewContainmentScheduledOperationRunning: Sendable {
    func flushPendingReport() async throws -> HomebrewContainmentExecutionResult?

    func executeScheduled(
        executionID: UUID,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewContainmentExecutionResult
}

package enum HomebrewContainmentScheduledResult: String, Equatable, Sendable {
    case contained
    case policyUnavailableOrStale = "policy-unavailable-or-stale"
    case stateUnavailable = "state-unavailable"
    case requiredCaskInstallUnavailable = "required-cask-install-unavailable"
    case reportDeliveryPending = "report-delivery-pending"
    case operationFailedClosed = "operation-failed-closed"

    package static let allFailureCases: [Self] = [
        .policyUnavailableOrStale,
        .stateUnavailable,
        .requiredCaskInstallUnavailable,
        .reportDeliveryPending,
        .operationFailedClosed,
    ]
}

package struct HomebrewContainmentScheduledPresentation: Equatable, Sendable {
    package let standardOutput: String
    package let exitStatus: Int32

    package init(result: HomebrewContainmentScheduledResult) {
        if result == .contained {
            standardOutput = "scheduled-contained\n"
            exitStatus = EXIT_SUCCESS
        } else {
            standardOutput = "scheduled-failed-closed: \(result.rawValue)\n"
            exitStatus = EXIT_SUCCESS
        }
    }
}

package struct HomebrewContainmentScheduledInvocationRunner: Sendable {
    private let policyEvaluator: any HomebrewContainmentScheduledPolicyEvaluating
    private let stateCollector: any HomebrewAuthoritativeStateCollecting
    private let operationRunner: any HomebrewContainmentScheduledOperationRunning
    private let invocationGate: any HomebrewContainmentInvocationGating
    private let executionID: @Sendable () async -> UUID

    package init(
        policyProvider: any HomebrewPolicyEnforcementContextProviding,
        predictor: any HomebrewDependencyPlanPredicting,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        executor: any HomebrewFixedOperationExecuting,
        reportSink: any HomebrewContainmentReportSinking,
        reportLatch: any HomebrewContainmentReportLatching =
            VolatileHomebrewContainmentReportLatch(),
        invocationGate: any HomebrewContainmentInvocationGating =
            DarwinHomebrewContainmentInvocationGate(),
        executionID: @escaping @Sendable () async -> UUID = { UUID() },
        mirrorAdmission: any HomebrewMirrorAdmitting
    ) {
        policyEvaluator = HomebrewContainmentScheduledPolicyEvaluator(
            provider: policyProvider
        )
        self.stateCollector = stateCollector
        operationRunner = HomebrewContainmentCoordinator(
            policyProvider: policyProvider,
            predictor: predictor,
            stateCollector: stateCollector,
            executor: executor,
            reportSink: reportSink,
            reportLatch: reportLatch,
            mirrorAdmission: mirrorAdmission
        )
        self.invocationGate = invocationGate
        self.executionID = executionID
    }

    package init(
        policyEvaluator: any HomebrewContainmentScheduledPolicyEvaluating,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        operationRunner: any HomebrewContainmentScheduledOperationRunning,
        invocationGate: any HomebrewContainmentInvocationGating,
        executionID: @escaping @Sendable () async -> UUID = { UUID() }
    ) {
        self.policyEvaluator = policyEvaluator
        self.stateCollector = stateCollector
        self.operationRunner = operationRunner
        self.invocationGate = invocationGate
        self.executionID = executionID
    }

    /// One scheduled check. Reading policy and package state is the slow part
    /// (a policy refresh and several Homebrew reads), so it runs without the
    /// invocation lease and a user's local change is not refused behind it
    /// (macos-agent #668). The lease is held to flush a retained report and,
    /// only when the plan found something to change, for a second plan and the
    /// mutations: that plan is re-read under the lease, so a change that ran in
    /// between cannot make the mutations act on a stale view.
    package func run() async throws -> HomebrewContainmentScheduledResult {
        if let pending = try await flushPendingUnderLease() {
            return pending
        }
        let readOnlyPlan = try await plan()
        guard case .operations(let candidate) = readOnlyPlan, !candidate.isEmpty else {
            return readOnlyPlan.terminalResult
        }

        let lease = try invocationGate.acquire()
        defer { lease.release() }
        if let pending = try await pendingReportResult() {
            return pending
        }
        let confirmedPlan = try await plan()
        guard case .operations(let operations) = confirmedPlan else {
            return confirmedPlan.terminalResult
        }
        for (operation, target) in operations {
            let result = try await operationRunner.executeScheduled(
                executionID: await executionID(),
                operation: operation,
                target: target
            )
            guard result.outcome == .executedContained else {
                return .operationFailedClosed
            }
            guard !result.reportDeliveryPending else {
                return .reportDeliveryPending
            }
        }
        return .contained
    }

    private func flushPendingUnderLease() async throws -> HomebrewContainmentScheduledResult? {
        let lease = try invocationGate.acquire()
        defer { lease.release() }
        return try await pendingReportResult()
    }

    private func pendingReportResult() async throws -> HomebrewContainmentScheduledResult? {
        guard let pending = try await operationRunner.flushPendingReport() else { return nil }
        guard pending.reportDeliveryPending else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return .reportDeliveryPending
    }

    private enum Plan {
        case failed(HomebrewContainmentScheduledResult)
        case operations([(HomebrewContainmentOperation, HomebrewPackageReferenceV1)])

        var terminalResult: HomebrewContainmentScheduledResult {
            switch self {
            case .failed(let result): result
            case .operations: .contained
            }
        }
    }

    /// Reads policy and state and names the closed operations that would
    /// bring the device into policy. It changes nothing.
    private func plan() async throws -> Plan {
        do {
            try await policyEvaluator.prepare()
        } catch {
            return .failed(.policyUnavailableOrStale)
        }

        let state: HomebrewAuthoritativePackageState
        do {
            state = try await stateCollector.collect()
        } catch {
            return .failed(.stateUnavailable)
        }
        let formulae = state.entries.compactMap {
            $0.reference.kind == .formula ? $0.reference.identity : nil
        }
        let casks = state.entries.compactMap {
            $0.reference.kind == .cask ? $0.reference.identity : nil
        }

        let evaluation: PolicyEvaluationResultV2
        do {
            evaluation = try await policyEvaluator.evaluate(
                formulae: formulae,
                casks: casks
            )
        } catch {
            return .failed(.policyUnavailableOrStale)
        }
        guard evaluation.deniedFormulae.isEmpty,
              evaluation.deniedCasks.isEmpty,
              !evaluation.localPathInstallDenied
        else {
            return .failed(.stateUnavailable)
        }
        guard evaluation.missingRequiredCasks.isEmpty else {
            // Homebrew's dependency output does not preserve package kind, so
            // scheduled cask install deliberately remains outside authority.
            return .failed(.requiredCaskInstallUnavailable)
        }

        return .operations(
            evaluation.prohibitedCasks.map {
                (HomebrewContainmentOperation.uninstall, reference(.cask, $0))
            } + evaluation.prohibitedFormulae.map {
                (HomebrewContainmentOperation.uninstall, reference(.formula, $0))
            } + evaluation.missingRequiredFormulae.map {
                (HomebrewContainmentOperation.install, reference(.formula, $0))
            }
        )
    }

    private func reference(
        _ kind: HomebrewPackageKindV1,
        _ identity: String
    ) -> HomebrewPackageReferenceV1 {
        HomebrewPackageReferenceV1(kind: kind, identity: identity)
    }
}
