import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("Homebrew containment coordinator")
struct HomebrewContainmentCoordinatorTests {
    @Test("a cask dependency never falls through to an admitted formula rule")
    func crossKindIdentityDoesNotFallThrough() async throws {
        let identity = "homebrew/core/shared"
        let target = reference(.formula, identity)
        let caskDependency = reference(.cask, identity)
        let policy = try await makePolicyContext(
            formulae: rules(admission: .allowlist, allowed: [identity]),
            casks: rules(admission: .allowlist)
        )
        let state = try authoritativeState([])
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: try canonicalizeHomebrewPackageReferencesV1([
                    target, caskDependency,
                ])
            )
        )
        let collector = StateCollector(states: [state])
        let executor = FixedExecutor()
        let sink = ReportSink()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: collector,
            executor: executor,
            reportSink: sink
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000001")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictedMemberDenied)
        #expect(await executor.executionCount == 0)
        #expect(await sink.reports.map(\.outcome) == [.predictedMemberDenied])
    }

    @Test("a changed authoritative pre-state prevents mutation")
    func preStateDriftPreventsMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let initial = try authoritativeState([])
        let changed = try authoritativeState([
            stateEntry(target, marker: 0x11),
        ])
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let sink = ReportSink()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: StateCollector(states: [initial, changed]),
            executor: executor,
            reportSink: sink
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000002")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .preStateChanged)
        #expect(await executor.executionCount == 0)
        #expect(await sink.reports.map(\.outcome) == [.preStateChanged])
    }

    @Test("an admitted change outside the predicted closure is recorded as divergence")
    func admittedDivergenceIsRecorded() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let divergence = reference(.cask, "homebrew/cask/visual-studio-code")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([
            stateEntry(target, marker: 0x21),
            stateEntry(divergence, marker: 0x22),
        ])
        let executor = FixedExecutor()
        let sink = ReportSink()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: executor,
            reportSink: sink
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000003")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .executedWithAdmittedDivergence)
        #expect(await executor.executionCount == 1)
        #expect(result.report?.unexpectedChanges == [
            HomebrewContainmentChangeV1(
                reference: divergence,
                change: .added,
                admission: .admitted
            ),
        ])
    }

    @Test("a denied actual change is a breach and triggers no remediation operation")
    func deniedActualChangeIsBreachWithoutAutoUninstall() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let deniedDivergence = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open, prohibited: [deniedDivergence.identity]),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([
            stateEntry(target, marker: 0x31),
            stateEntry(deniedDivergence, marker: 0x32),
        ])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000004")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .containmentBreach)
        #expect(await executor.executionCount == 1)
        #expect(result.report?.unexpectedChanges == [
            HomebrewContainmentChangeV1(
                reference: deniedDivergence,
                change: .added,
                admission: .denied
            ),
        ])
    }

    @Test("scheduled reconciliation may remove an exact prohibited target")
    func scheduledReconciliationRemovesProhibitedTarget() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open, prohibited: [target.identity]),
            casks: rules(admission: .open)
        )
        let installed = try authoritativeState([
            stateEntry(target, marker: 0x33),
        ])
        let absent = try authoritativeState([])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .uninstall,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [installed, installed, absent]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeScheduled(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000104")!,
            operation: .uninstall,
            target: target
        )

        #expect(result.outcome == .executedContained)
        #expect(result.report?.unexpectedChanges == [])
        #expect(await executor.executionCount == 1)
    }

    @Test("scheduled formula install loses authority when it is no longer required")
    func scheduledInstallRechecksRequiredAuthority() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let required = try await makePolicyContext(
            formulae: rules(
                admission: .open,
                required: [target.identity]
            ),
            casks: rules(admission: .open)
        )
        let noLongerRequired = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let absent = try authoritativeState([])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [required, noLongerRequired]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [absent, absent]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeScheduled(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000105")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictedMemberDenied)
        #expect(await executor.executionCount == 0)
    }

    @Test("failure to establish post-state is containment unknown")
    func missingPostStateIsContainmentUnknown() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000005")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(result.report?.postStateDigest == nil)
        #expect(await executor.executionCount == 1)
    }

    @Test("direct target denial performs no prediction or mutation")
    func targetDenialPerformsNoMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let collector = StateCollector(states: [try authoritativeState([])])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: collector,
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000006")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .targetDenied)
        #expect(await predictor.predictionCount == 0)
        #expect(await executor.executionCount == 0)
    }

    @Test("unavailable prediction performs no mutation")
    func unavailablePredictionPerformsNoMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: [try authoritativeState([])]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000007")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictionUnavailableOrAmbiguous)
        #expect(await executor.executionCount == 0)
    }

    @Test("a prediction that substitutes the operation is ambiguous and performs no mutation")
    func mismatchedPredictionPerformsNoMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .upgrade,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [try authoritativeState([])]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000b")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictionUnavailableOrAmbiguous)
        #expect(await executor.executionCount == 0)
    }

    @Test("a successful operation whose actual changes stay inside the plan is contained")
    func successfulContainedExecution() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([stateEntry(target, marker: 0x41)])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000008")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .executedContained)
        #expect(result.report?.unexpectedChanges == [])
    }

    @Test("an unavailable report sink preserves the closed local outcome")
    func unavailableReportSinkPreservesLocalOutcome() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([stateEntry(target, marker: 0x42)])
        let executor = FixedExecutor()
        let fixture = try ContainmentReportLatchDirectoryFixture()
        let latch = fixture.latch()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: executor,
            reportSink: UnavailableReportSink(),
            reportLatch: latch
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000011")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .executedContained)
        #expect(result.report?.outcome == .executedContained)
        #expect(result.reportDeliveryPending)
        #expect(await executor.executionCount == 1)
        #expect(try fixture.latch().pendingReport() == result.report)
    }

    @Test("an unavailable pending delivery prevents a later mutation")
    func unavailablePendingDeliveryPreventsLaterMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let executor = FixedExecutor()
        let latch = VolatileHomebrewContainmentReportLatch()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [state, state, state]),
            executor: executor,
            reportSink: UnavailableReportSink(),
            reportLatch: latch
        )

        let first = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000012")!,
            operation: .install,
            target: target
        )
        let second = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000013")!,
            operation: .uninstall,
            target: target
        )

        #expect(first.reportDeliveryPending)
        #expect(second == first)
        #expect(await executor.executionCount == 1)
    }

    @Test("a successful replay clears the pending report before the next mutation")
    func successfulReplayClearsPendingReport() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let executor = FixedExecutor()
        let latch = VolatileHomebrewContainmentReportLatch()
        let sink = SequencedReportSink(failures: [true, false, false])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [state, state, state, state, state, state]),
            executor: executor,
            reportSink: sink,
            reportLatch: latch
        )

        let first = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000014")!,
            operation: .install,
            target: target
        )
        let second = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000015")!,
            operation: .install,
            target: target
        )

        #expect(first.reportDeliveryPending)
        #expect(!second.reportDeliveryPending)
        #expect(latch.pendingReport() == nil)
        #expect(await sink.submissionCount == 3)
        #expect(await executor.executionCount == 2)
    }

    @Test("failed post-mutation refinement preserves durable unknown evidence")
    func failedRefinementPreservesUnknownEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([stateEntry(target, marker: 0x43)])
        let executor = FixedExecutor()
        let latch = RefinementFailingReportLatch()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: executor,
            reportSink: ReportSink(),
            reportLatch: latch
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000016")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(result.reportDeliveryPending)
        #expect(result.report?.outcome == .containmentUnknown)
        #expect(await executor.executionCount == 1)
        #expect(latch.pendingReport() == result.report)
    }

    @Test("a failed fixed operation still collects post-state and records contained failure")
    func failedContainedExecution() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let collector = StateCollector(states: [preState, preState, preState])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: collector,
            executor: FixedExecutor(failing: true),
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000009")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .executionFailedContained)
        #expect(result.report?.postStateDigest != nil)
        #expect(await collector.collectionCount == 3)
    }

    @Test("unavailable policy fails closed before prediction or mutation")
    func unavailablePolicyFailsClosed() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let collector = StateCollector(states: [try authoritativeState([])])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(failing: true),
            predictor: predictor,
            stateCollector: collector,
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000a")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(result.report == nil)
        #expect(await predictor.predictionCount == 0)
        #expect(await collector.collectionCount == 0)
        #expect(await executor.executionCount == 0)
    }

    @Test("policy authority is reacquired at every serialized operation boundary")
    func policyIsReacquiredAtEveryOperationBoundary() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let admitted = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let denied = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let provider = PolicyProvider(contexts: [admitted, admitted, denied])
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: provider,
            predictor: predictor,
            stateCollector: StateCollector(states: [state, state, state, state]),
            executor: executor,
            reportSink: ReportSink()
        )

        let first = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000c")!,
            operation: .install,
            target: target
        )
        let second = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000d")!,
            operation: .install,
            target: target
        )

        #expect(first.outcome == .executedContained)
        #expect(second.outcome == .targetDenied)
        #expect(await provider.requestCount == 3)
        #expect(await predictor.predictionCount == 1)
        #expect(await executor.executionCount == 1)
    }

    @Test("a policy transition during prediction is enforced before mutation")
    func policyTransitionDuringPredictionPreventsMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let admitted = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let denied = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let executor = FixedExecutor()
        let provider = PolicyProvider(contexts: [admitted, denied])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: provider,
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [
                try authoritativeState([]), try authoritativeState([]),
            ]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000e")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictedMemberDenied)
        #expect(result.report?.effectiveRevision == denied.effectiveRevision)
        #expect(await provider.requestCount == 2)
        #expect(await executor.executionCount == 0)
    }

    @Test("a concurrent operation fails closed while one mutation boundary is active")
    func concurrentOperationFailsClosed() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let predictor = BlockingPlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: StateCollector(states: [state, state, state]),
            executor: executor,
            reportSink: ReportSink()
        )
        let first = Task {
            try await coordinator.execute(
                executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000f")!,
                operation: .install,
                target: target
            )
        }
        await predictor.waitUntilEntered()

        await #expect(throws: HomebrewContainmentCoordinatorError.operationInProgress) {
            try await coordinator.execute(
                executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000010")!,
                operation: .uninstall,
                target: target
            )
        }
        await predictor.release()

        #expect(try await first.value.outcome == .executedContained)
        #expect(await executor.executionCount == 1)
    }

    private func reference(
        _ kind: HomebrewPackageKindV1,
        _ identity: String
    ) -> HomebrewPackageReferenceV1 {
        HomebrewPackageReferenceV1(kind: kind, identity: identity)
    }

    private func authoritativeState(
        _ entries: [HomebrewAuthoritativePackageState.Entry]
    ) throws -> HomebrewAuthoritativePackageState {
        try HomebrewAuthoritativePackageState(entries: entries)
    }

    private func stateEntry(
        _ reference: HomebrewPackageReferenceV1,
        marker: UInt8
    ) -> HomebrewAuthoritativePackageState.Entry {
        HomebrewAuthoritativePackageState.Entry(
            reference: reference,
            contentDigest: Data(
                repeating: marker,
                count: Int(HomebrewContainmentReportV1Limits.digestBytes)
            )
        )
    }

    private func makePolicyContext(
        formulae: EffectivePolicyRulesV2,
        casks: EffectivePolicyRulesV2
    ) async throws -> PolicyEnforcementContext {
        let payload = EffectivePolicyPayloadV2(formulae: formulae, casks: casks)
        let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
        let privateKey = P256.Signing.PrivateKey()
        let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            privateKey.publicKey.x963Representation
        )
        let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
        let pinnedTrust = PolicyPinnedTrustV2(
            instanceId: "20000000-0000-4000-8000-000000000002",
            deviceId: "30000000-0000-4000-8000-000000000003",
            policyKeyEpoch: 7,
            policyRootPublicKey: publicKey,
            policyRootFingerprint: fingerprint
        )
        var envelope = EffectivePolicyEnvelopeV2(
            instanceId: pinnedTrust.instanceId,
            deviceId: pinnedTrust.deviceId,
            baselineRevision: 11,
            effectiveRevision: 13,
            signingKeyEpoch: pinnedTrust.policyKeyEpoch,
            issuedAt: 1_800_000_000,
            payload: payload,
            canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: payloadBytes))
            ),
            canonicalPayloadLength: UInt64(payloadBytes.count),
            signatures: [
                EffectivePolicySignatureV2(
                    epoch: pinnedTrust.policyKeyEpoch,
                    signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                            try privateKey.signature(for: Data()).rawRepresentation
                        )
                    )
                ),
            ]
        )
        envelope.signatures[0].signature = try DeviceAuthenticationProtocolV1
            .normalizeP1363Signature(
                EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                    try privateKey.signature(
                        for: EffectivePolicyProtocolV2.buildSignedBytes(envelope)
                    ).rawRepresentation
                )
            )
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: pinnedTrust,
            envelope: envelope
        )
        return try await PolicyTrustManager(
            store: TestPolicyStore(record: .valid(state))
        ).enforcementContext()
    }

    private func rules(
        admission: PolicyAdmissionV2,
        allowed: [String] = [],
        required: [String] = [],
        prohibited: [String] = []
    ) -> EffectivePolicyRulesV2 {
        EffectivePolicyRulesV2(
            admission: admission,
            allowed: allowed,
            required: required,
            prohibited: prohibited
        )
    }
}

private actor PlanPredictor: HomebrewDependencyPlanPredicting {
    private let plan: HomebrewDependencyPlanV2?
    private(set) var predictionCount = 0

    init(plan: HomebrewDependencyPlanV2) {
        self.plan = plan
    }

    init(failing: Bool) {
        plan = nil
    }

    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2 {
        predictionCount += 1
        guard let plan else { throw TestBoundaryError.unavailable }
        return plan
    }
}

private actor PolicyProvider: HomebrewPolicyEnforcementContextProviding {
    private var contexts: [PolicyEnforcementContext]
    private let failing: Bool
    private(set) var requestCount = 0

    init(contexts: [PolicyEnforcementContext]) {
        self.contexts = contexts
        failing = false
    }

    init(failing: Bool) {
        contexts = []
        self.failing = failing
    }

    func enforcementContext() throws -> PolicyEnforcementContext {
        requestCount += 1
        guard !failing, !contexts.isEmpty else { throw TestBoundaryError.exhausted }
        return contexts.count == 1 ? contexts[0] : contexts.removeFirst()
    }
}

private actor BlockingPlanPredictor: HomebrewDependencyPlanPredicting {
    private let plan: HomebrewDependencyPlanV2
    private let entered = AsyncStream<Void>.makeStream()
    private let released = AsyncStream<Void>.makeStream()

    init(plan: HomebrewDependencyPlanV2) {
        self.plan = plan
    }

    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2 {
        entered.continuation.yield()
        for await _ in released.stream { break }
        return plan
    }

    func waitUntilEntered() async {
        for await _ in entered.stream { break }
    }

    func release() {
        released.continuation.yield()
        released.continuation.finish()
    }
}

private actor StateCollector: HomebrewAuthoritativeStateCollecting {
    private var remainingStates: [HomebrewAuthoritativePackageState]
    private(set) var collectionCount = 0

    init(states: [HomebrewAuthoritativePackageState]) {
        remainingStates = states
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        collectionCount += 1
        guard !remainingStates.isEmpty else { throw TestBoundaryError.exhausted }
        return remainingStates.removeFirst()
    }
}

private actor FixedExecutor: HomebrewFixedOperationExecuting {
    private let failing: Bool
    private(set) var executionCount = 0

    init(failing: Bool = false) {
        self.failing = failing
    }

    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) throws {
        executionCount += 1
        if failing {
            throw TestBoundaryError.unavailable
        }
    }
}

private actor ReportSink: HomebrewContainmentReportSinking {
    private(set) var reports: [HomebrewContainmentReportV1] = []

    func submit(_ report: HomebrewContainmentReportV1) {
        reports.append(report)
    }
}

private struct UnavailableReportSink: HomebrewContainmentReportSinking {
    func submit(_ report: HomebrewContainmentReportV1) throws {
        throw TestBoundaryError.unavailable
    }
}

private actor SequencedReportSink: HomebrewContainmentReportSinking {
    private var failures: [Bool]
    private(set) var submissionCount = 0

    init(failures: [Bool]) {
        self.failures = failures
    }

    func submit(_ report: HomebrewContainmentReportV1) throws {
        submissionCount += 1
        guard !failures.isEmpty else { throw TestBoundaryError.exhausted }
        if failures.removeFirst() { throw TestBoundaryError.unavailable }
    }
}

private final class RefinementFailingReportLatch:
    HomebrewContainmentReportLatching, @unchecked Sendable
{
    private let lock = NSLock()
    private var report: HomebrewContainmentReportV1?

    func pendingReport() -> HomebrewContainmentReportV1? {
        lock.withLock { report }
    }

    func retain(_ report: HomebrewContainmentReportV1) throws {
        try lock.withLock {
            guard self.report == nil else { throw TestBoundaryError.unavailable }
            self.report = report
        }
    }

    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {
        throw TestBoundaryError.unavailable
    }

    func clear(_ report: HomebrewContainmentReportV1) throws {
        try lock.withLock {
            guard self.report == report else { throw TestBoundaryError.unavailable }
            self.report = nil
        }
    }
}

private final class ContainmentReportLatchDirectoryFixture: @unchecked Sendable {
    let path: String

    init() throws {
        path = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(
                path: "brewmdm-containment-report-latch-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
            .path
        try FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: false
        )
        guard chown(path, geteuid(), getegid()) == 0,
              chmod(path, S_IRWXU) == 0
        else {
            throw TestBoundaryError.unavailable
        }
    }

    func latch() -> DarwinHomebrewContainmentReportLatch {
        DarwinHomebrewContainmentReportLatch(
            testDirectory: path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private actor TestPolicyStore: PolicyTrustStore {
    private var record: PolicyTrustStoreRecord

    init(record: PolicyTrustStoreRecord) {
        self.record = record
    }

    func transaction<Result: Sendable>(
        _ body: @Sendable (PolicyTrustStoreRecord) throws
            -> PolicyTrustStoreMutation<Result>
    ) async throws -> Result {
        switch try body(record) {
        case .noChange(let result):
            return result
        case .replace(let state, let result):
            record = .valid(state)
            return result
        }
    }
}

private enum TestBoundaryError: Error {
    case exhausted
    case unavailable
}
