import BrewMDMPolicy
import BrewMDMProtocol
import Foundation

/// One package operation through the containment coordinator. The production
/// conformance is the coordinator itself; tests use a recording double.
package protocol HomebrewContainmentLocalOperationRunning: Sendable {
    func execute(
        executionID: UUID,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewContainmentExecutionResult
}

extension HomebrewContainmentCoordinator: HomebrewContainmentLocalOperationRunning {}

package struct HomebrewContainmentLocalUpgradeAttempt: Equatable, Sendable {
    package let target: HomebrewPackageReferenceV1
    package let result: HomebrewContainmentExecutionResult

    package init(target: HomebrewPackageReferenceV1, result: HomebrewContainmentExecutionResult) {
        self.target = target
        self.result = result
    }
}

/// A user's forwarded `brew upgrade` with no operand (macos-agent #440): every
/// installed, outdated formula goes through the coordinator one at a time, as
/// its own audited, policy-admitted upgrade. A refused or failed formula does
/// not stop the others, as native Homebrew carries on past one failure; the
/// aggregate outcome names the first one that did not complete. Casks are not
/// included: cask upgrade stays a policy-admitted remote operation.
package struct HomebrewContainmentLocalUpgradeAllRunner: Sendable {
    private let stateCollector: any HomebrewAuthoritativeStateCollecting
    private let operationRunner: any HomebrewContainmentLocalOperationRunning
    private let invocationGate: any HomebrewContainmentInvocationGating
    private let executionID: @Sendable () -> UUID

    /// Production passes the containment coordinator as `operationRunner`.
    package init(
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        operationRunner: any HomebrewContainmentLocalOperationRunning,
        invocationGate: any HomebrewContainmentInvocationGating =
            DarwinHomebrewContainmentInvocationGate(),
        executionID: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        self.stateCollector = stateCollector
        self.operationRunner = operationRunner
        self.invocationGate = invocationGate
        self.executionID = executionID
    }

    package func run() async throws -> [HomebrewContainmentLocalUpgradeAttempt] {
        let lease = try invocationGate.acquire()
        defer { lease.release() }
        let state = try await stateCollector.collect()
        let targets = state.entries
            .filter { $0.reference.kind == .formula && $0.isOutdated }
            .map(\.reference)
        let stopOutcomes: Set<HomebrewContainmentOutcomeV1> = [
            .policyUnavailableOrCorrupt, .containmentBreach, .containmentUnknown,
        ]
        var attempts: [HomebrewContainmentLocalUpgradeAttempt] = []
        for target in targets {
            let result = try await operationRunner.execute(
                executionID: executionID(),
                operation: .upgrade,
                target: target
            )
            attempts.append(HomebrewContainmentLocalUpgradeAttempt(target: target, result: result))
            if result.reportDeliveryPending || stopOutcomes.contains(result.outcome) {
                break
            }
        }
        return attempts
    }

    /// Executed-contained when every attempted formula completed (or none was
    /// outdated); otherwise the first outcome that did not complete.
    package static func aggregate(
        _ attempts: [HomebrewContainmentLocalUpgradeAttempt]
    ) -> HomebrewContainmentExecutionResult {
        let completed: Set<HomebrewContainmentOutcomeV1> = [.executedContained, .executedWithAdmittedDivergence]
        let incomplete = attempts.first { !completed.contains($0.result.outcome) }
        return HomebrewContainmentExecutionResult(
            outcome: incomplete?.result.outcome ?? .executedContained,
            report: nil,
            reportDeliveryPending: attempts.contains { $0.result.reportDeliveryPending }
        )
    }
}

/// The verified policy as a forwarded `brew update` uses it: the explicit deny
/// lists for native Homebrew, and the full admission check for every package
/// that appears in the prefix during the update.
package struct HomebrewLocalUpdatePolicy: Sendable {
    package let deny: HomebrewLocalUpdateDenyProjection
    package let admits: @Sendable ([HomebrewPackageReferenceV1]) -> Bool

    package init(
        deny: HomebrewLocalUpdateDenyProjection,
        admits: @escaping @Sendable ([HomebrewPackageReferenceV1]) -> Bool
    ) {
        self.deny = deny
        self.admits = admits
    }

    package init?(context: PolicyEnforcementContext) {
        let evaluator = context.evaluator
        guard let deny = HomebrewLocalUpdateDenyProjection(
            prohibitedFormulae: evaluator.prohibitedFormulae,
            prohibitedCasks: evaluator.prohibitedCasks
        ) else { return nil }
        // The same per-package admission the coordinator applies to an
        // unexpected change: kind rules, forbidden packages and allowed taps.
        self.init(deny: deny) { references in
            references.allSatisfy { reference in
                evaluator.admission(for: PolicyPackageEvaluationInputV2(
                    kind: reference.kind == .formula ? .formula : .cask,
                    identity: reference.identity,
                    isLocalPath: false
                )) == .admitted
            }
        }
    }
}

/// A user's forwarded `brew update` (macos-agent #440). Native update runs with
/// Homebrew's own migrations, as the owner ruled on 2026-12-08: a replacement
/// package Homebrew installs is allowed, refused up front when the verified
/// deny lists name it, and checked against the full verified policy afterwards.
/// A package that appears and is not admitted is a containment breach. The
/// whole run holds the containment invocation lease, and, as the coordinator
/// does before any mutation, nothing runs while a containment report still
/// awaits delivery or recovery: the prefix must not change under it.
package struct HomebrewContainmentLocalUpdateRunner: Sendable {
    private let policy: @Sendable () async throws -> HomebrewLocalUpdatePolicy
    private let stateCollector: any HomebrewAuthoritativeStateCollecting
    private let updater: any HomebrewLocalUpdateRunning
    private let invocationGate: any HomebrewContainmentInvocationGating
    private let reportLatch: any HomebrewContainmentReportLatching

    package init(
        policyProvider: any HomebrewPolicyEnforcementContextProviding,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        updater: any HomebrewLocalUpdateRunning,
        reportLatch: any HomebrewContainmentReportLatching,
        invocationGate: any HomebrewContainmentInvocationGating =
            DarwinHomebrewContainmentInvocationGate()
    ) {
        self.init(
            policy: {
                guard let policy = HomebrewLocalUpdatePolicy(
                    context: try await policyProvider.enforcementContext()
                ) else { throw HomebrewContainmentCoordinatorError.invalidState }
                return policy
            },
            stateCollector: stateCollector,
            updater: updater,
            invocationGate: invocationGate,
            reportLatch: reportLatch
        )
    }

    package init(
        policy: @escaping @Sendable () async throws -> HomebrewLocalUpdatePolicy,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        updater: any HomebrewLocalUpdateRunning,
        invocationGate: any HomebrewContainmentInvocationGating,
        reportLatch: any HomebrewContainmentReportLatching = VolatileHomebrewContainmentReportLatch()
    ) {
        self.policy = policy
        self.stateCollector = stateCollector
        self.updater = updater
        self.invocationGate = invocationGate
        self.reportLatch = reportLatch
    }

    package func run() async throws -> HomebrewContainmentExecutionResult {
        let lease = try invocationGate.acquire()
        defer { lease.release() }
        if let pending = try reportLatch.pendingReport() {
            return HomebrewContainmentExecutionResult(
                outcome: pending.outcome,
                report: pending,
                reportDeliveryPending: true
            )
        }
        return HomebrewContainmentExecutionResult(outcome: try await update(), report: nil)
    }

    private func update() async throws -> HomebrewContainmentOutcomeV1 {
        let admitted: HomebrewLocalUpdatePolicy
        do {
            admitted = try await policy()
        } catch {
            return .policyUnavailableOrCorrupt
        }
        let before: HomebrewAuthoritativePackageState
        do {
            before = try await stateCollector.collect()
        } catch {
            // Without a before state no appearing package could be checked.
            return .predictionUnavailableOrAmbiguous
        }
        var childSucceeded = true
        do {
            try await updater.runLocalUpdate(deny: admitted.deny)
        } catch {
            childSucceeded = false
        }
        let after: HomebrewAuthoritativePackageState
        do {
            after = try await stateCollector.collect()
        } catch {
            return .containmentUnknown
        }
        let previous = Set(before.entries.map { Self.key($0.reference) })
        let appeared = after.entries.map(\.reference).filter { !previous.contains(Self.key($0)) }
        guard appeared.isEmpty || admitted.admits(appeared) else { return .containmentBreach }
        return childSucceeded ? .executedContained : .executionFailedContained
    }

    private static func key(_ reference: HomebrewPackageReferenceV1) -> String {
        "\(reference.kind.rawValue):\(reference.identity)"
    }
}
