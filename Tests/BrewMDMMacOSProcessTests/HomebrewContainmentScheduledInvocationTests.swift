import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("scheduled Homebrew containment invocation")
struct HomebrewContainmentScheduledInvocationTests {
    @Test("an unavailable or stale policy fails closed before state collection")
    func unavailablePolicyFailsClosed() async throws {
        let policy = ScheduledPolicyEvaluator(error: .unavailable)
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let operations = ScheduledOperationRunner()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .policyUnavailableOrStale)
        #expect(await collector.callCount == 0)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("a pending report is retried even when no policy operation is needed")
    func pendingReportIsRetriedBeforeEvaluation() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation())
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let operations = ScheduledOperationRunner(pendingFlush: true)
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .reportDeliveryPending)
        #expect(await policy.callCount == 0)
        #expect(await collector.callCount == 0)
        #expect(await operations.flushCount == 1)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("a missing required cask fails closed without attempting any mutation")
    func requiredCaskInstallRemainsUnavailable() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation(
            prohibitedFormulae: ["homebrew/core/wget"],
            missingRequiredFormulae: ["homebrew/core/git"],
            missingRequiredCasks: ["homebrew/cask/firefox"]
        ))
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let operations = ScheduledOperationRunner()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .requiredCaskInstallUnavailable)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("reconciliation emits only the closed operation vocabulary in deterministic order")
    func reconciliationUsesOnlyClosedOperations() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation(
            prohibitedFormulae: ["homebrew/core/wget"],
            prohibitedCasks: ["homebrew/cask/firefox"],
            missingRequiredFormulae: ["homebrew/core/git"]
        ))
        let collector = ScheduledStateCollector(state: try scheduledState([
            scheduledEntry(.formula, "homebrew/core/wget", marker: 0x11),
            scheduledEntry(.cask, "homebrew/cask/firefox", marker: 0x12),
        ]))
        let operations = ScheduledOperationRunner()
        let executionIDs = ScheduledExecutionIDs()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate(),
            executionID: { await executionIDs.next() }
        )

        let result = try await runner.run()

        #expect(result == .contained)
        #expect(await operations.recordedOperations == [
            ScheduledOperation(
                operation: .uninstall,
                target: HomebrewPackageReferenceV1(
                    kind: .cask,
                    identity: "homebrew/cask/firefox"
                )
            ),
            ScheduledOperation(
                operation: .uninstall,
                target: HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: "homebrew/core/wget"
                )
            ),
            ScheduledOperation(
                operation: .install,
                target: HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: "homebrew/core/git"
                )
            ),
        ])
    }

    @Test("the first closed operation result stops the cycle")
    func closedOperationStopsCycle() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation(
            prohibitedFormulae: ["homebrew/core/wget"],
            missingRequiredFormulae: ["homebrew/core/git"]
        ))
        let operations = ScheduledOperationRunner(
            results: [HomebrewContainmentExecutionResult(
                outcome: .executionFailedContained,
                report: nil
            )]
        )
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: ScheduledStateCollector(state: try scheduledState([])),
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .operationFailedClosed)
        #expect(await operations.recordedOperations.count == 1)
    }

    @Test("state collection failure fails closed with no scheduled operation")
    func stateCollectionFailureFailsClosed() async throws {
        let collector = ScheduledStateCollector(error: .unavailable)
        let operations = ScheduledOperationRunner()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: ScheduledPolicyEvaluator(result: scheduledEvaluation()),
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .stateUnavailable)
        #expect(await collector.callCount == 1)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("a refusing invocation gate invokes no downstream scheduled work")
    func refusingInvocationGateStopsBeforeDownstreamWork() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation())
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let operations = ScheduledOperationRunner()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledRefusingInvocationGate()
        )

        await #expect(throws: ScheduledTestError.unavailable) {
            _ = try await runner.run()
        }

        #expect(await policy.callCount == 0)
        #expect(await collector.callCount == 0)
        #expect(await operations.flushCount == 0)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("scheduled presentation is fixed and closed")
    func presentationIsFixedAndClosed() {
        #expect(HomebrewContainmentScheduledPresentation(
            result: .contained
        ).standardOutput == "scheduled-contained\n")
        #expect(HomebrewContainmentScheduledPresentation(
            result: .contained
        ).exitStatus == 0)

        for result in HomebrewContainmentScheduledResult.allFailureCases {
            let presentation = HomebrewContainmentScheduledPresentation(result: result)
            #expect(
                presentation.standardOutput
                    == "scheduled-failed-closed: \(result.rawValue)\n"
            )
            #expect(presentation.exitStatus == 0)
        }
    }
}

private enum ScheduledTestError: Error {
    case unavailable
}

private actor ScheduledPolicyEvaluator: HomebrewContainmentScheduledPolicyEvaluating {
    private let result: PolicyEvaluationResultV2?
    private let error: ScheduledTestError?
    private(set) var callCount = 0

    init(result: PolicyEvaluationResultV2) {
        self.result = result
        error = nil
    }

    init(error: ScheduledTestError) {
        result = nil
        self.error = error
    }

    func prepare() throws {
        if let error { throw error }
    }

    func evaluate(
        formulae: [String],
        casks: [String]
    ) throws -> PolicyEvaluationResultV2 {
        callCount += 1
        if let error { throw error }
        return result!
    }
}

private actor ScheduledStateCollector: HomebrewAuthoritativeStateCollecting {
    private let state: HomebrewAuthoritativePackageState?
    private let error: ScheduledTestError?
    private(set) var callCount = 0

    init(state: HomebrewAuthoritativePackageState) {
        self.state = state
        error = nil
    }

    init(error: ScheduledTestError) {
        state = nil
        self.error = error
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        callCount += 1
        if let error { throw error }
        return state!
    }
}

private struct ScheduledOperation: Equatable, Sendable {
    let operation: HomebrewContainmentOperation
    let target: HomebrewPackageReferenceV1
}

private actor ScheduledOperationRunner: HomebrewContainmentScheduledOperationRunning {
    private let pendingFlush: Bool
    private var results: [HomebrewContainmentExecutionResult]
    private(set) var flushCount = 0
    private(set) var recordedOperations: [ScheduledOperation] = []

    init(
        pendingFlush: Bool = false,
        results: [HomebrewContainmentExecutionResult] = []
    ) {
        self.pendingFlush = pendingFlush
        self.results = results
    }

    func flushPendingReport() -> HomebrewContainmentExecutionResult? {
        flushCount += 1
        guard pendingFlush else { return nil }
        return HomebrewContainmentExecutionResult(
            outcome: .containmentUnknown,
            report: nil,
            reportDeliveryPending: true
        )
    }

    func executeScheduled(
        executionID: UUID,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) -> HomebrewContainmentExecutionResult {
        recordedOperations.append(ScheduledOperation(operation: operation, target: target))
        if !results.isEmpty { return results.removeFirst() }
        return HomebrewContainmentExecutionResult(outcome: .executedContained, report: nil)
    }
}

private struct ScheduledInvocationGate: HomebrewContainmentInvocationGating {
    func acquire() -> any HomebrewContainmentInvocationLease {
        ScheduledInvocationLease()
    }
}

private struct ScheduledRefusingInvocationGate: HomebrewContainmentInvocationGating {
    func acquire() throws -> any HomebrewContainmentInvocationLease {
        throw ScheduledTestError.unavailable
    }
}

private final class ScheduledInvocationLease:
    HomebrewContainmentInvocationLease, @unchecked Sendable
{
    func release() {}
}

private actor ScheduledExecutionIDs {
    private var ordinal: UInt32 = 1

    func next() -> UUID {
        defer { ordinal += 1 }
        return UUID(uuidString: String(
            format: "20000000-0000-4000-8000-%012u",
            ordinal
        ))!
    }
}

private func scheduledEvaluation(
    prohibitedFormulae: [String] = [],
    prohibitedCasks: [String] = [],
    missingRequiredFormulae: [String] = [],
    missingRequiredCasks: [String] = []
) -> PolicyEvaluationResultV2 {
    PolicyEvaluationResultV2(
        prohibitedFormulae: prohibitedFormulae,
        prohibitedCasks: prohibitedCasks,
        missingRequiredFormulae: missingRequiredFormulae,
        missingRequiredCasks: missingRequiredCasks,
        deniedFormulae: [],
        deniedCasks: [],
        localPathInstallDenied: false
    )
}

private func scheduledState(
    _ entries: [HomebrewAuthoritativePackageState.Entry]
) throws -> HomebrewAuthoritativePackageState {
    try HomebrewAuthoritativePackageState(entries: entries)
}

private func scheduledEntry(
    _ kind: HomebrewPackageKindV1,
    _ identity: String,
    marker: UInt8
) -> HomebrewAuthoritativePackageState.Entry {
    HomebrewAuthoritativePackageState.Entry(
        reference: HomebrewPackageReferenceV1(kind: kind, identity: identity),
        contentDigest: Data(repeating: marker, count: 32)
    )
}
