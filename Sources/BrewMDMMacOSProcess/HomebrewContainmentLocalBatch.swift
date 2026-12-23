import BrewMDMPolicy
import BrewMDMProtocol
import Foundation

/// One package operation through the containment coordinator. The production
/// conformance is the coordinator itself; tests use a recording double.
package protocol HomebrewContainmentLocalOperationRunning: Sendable {
    func refusalBeforeCollectingTargets() async throws -> HomebrewContainmentExecutionResult?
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

package enum HomebrewContainmentLocalUpgradeBatch: Sendable {
    case refused(HomebrewContainmentExecutionResult)
    case attempted([HomebrewContainmentLocalUpgradeAttempt])

    package var attempts: [HomebrewContainmentLocalUpgradeAttempt] {
        guard case .attempted(let attempts) = self else { return [] }
        return attempts
    }
}

/// A user's forwarded `brew upgrade` with no operand (macos-agent #440): every
/// installed, outdated formula goes through the coordinator one at a time, as
/// its own audited, policy-admitted upgrade. A formula an earlier step already
/// brought current as a dependency needs no change and is neither run nor
/// recorded as denied. Package refusals do not stop the others, but a fleet
/// refusal or pending report does. Cask upgrade stays a
/// policy-admitted remote operation.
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

    package func run() async throws -> HomebrewContainmentLocalUpgradeBatch {
        let lease = try invocationGate.acquire()
        defer { lease.release() }
        if let refusal = try await operationRunner.refusalBeforeCollectingTargets() {
            return .refused(refusal)
        }
        let state = try await stateCollector.collect()
        let targets = state.entries
            .filter { $0.reference.kind == .formula && $0.isOutdated }
            .map(\.reference)
        let stopOutcomes: Set<HomebrewContainmentOutcomeV1> = [
            .policyUnavailableOrCorrupt, .containmentBreach, .containmentUnknown,
        ]
        var attempts: [HomebrewContainmentLocalUpgradeAttempt] = []
        for (index, target) in targets.enumerated() {
            // An earlier upgrade may have brought this formula current as a
            // dependency, so read the state again and leave a formula that needs
            // no change alone. A refused
            // formula is still outdated and goes to the coordinator. If the
            // state cannot be read, the coordinator makes its own decision.
            if index > 0, let latest = try? await stateCollector.collect(),
               !latest.entries.contains(where: { $0.reference == target && $0.isOutdated })
            {
                continue
            }
            let result = try await operationRunner.execute(
                executionID: executionID(),
                operation: .upgrade,
                target: target
            )
            // It became current or was removed since the targets were read.
            if result.localAnswer == .alreadyCurrent || result.localAnswer == .notInstalled { continue }
            attempts.append(HomebrewContainmentLocalUpgradeAttempt(target: target, result: result))
            if result.localWritesDenied || result.reportDeliveryPending || stopOutcomes.contains(result.outcome) {
                break
            }
        }
        return .attempted(attempts)
    }

    /// Preserve a batch-wide refusal, including one received after an earlier
    /// package-level refusal. An admitted empty batch still succeeds.
    package static func aggregate(_ batch: HomebrewContainmentLocalUpgradeBatch) -> HomebrewContainmentExecutionResult {
        if case .refused(let result) = batch { return result }
        let attempts = batch.attempts
        if let refused = attempts.first(where: { $0.result.localWritesDenied }) { return refused.result }
        // Policy loss stops the whole batch. Earlier attempts keep their own
        // recorded results, but cannot replace this retryable stop reason.
        if let stop = attempts.last?.result, stop.outcome == .policyUnavailableOrCorrupt { return stop }
        let completed: Set<HomebrewContainmentOutcomeV1> = [.executedContained, .executedWithAdmittedDivergence]
        // A policy or containment refusal speaks before a mirror refusal.
        let incompletes = attempts.filter { !completed.contains($0.result.outcome) }
        let incomplete = incompletes.first { $0.result.localAnswer == nil } ?? incompletes.first
        return HomebrewContainmentExecutionResult(
            outcome: incomplete?.result.outcome ?? .executedContained,
            report: nil,
            reportDeliveryPending: attempts.contains { $0.result.reportDeliveryPending },
            localAnswer: incomplete?.result.localAnswer
        )
    }
}

/// The verified policy as a forwarded `brew update` uses it: the explicit deny
/// lists for native Homebrew, and the full admission check for every package
/// that appears in the prefix during the update.
package struct HomebrewLocalUpdatePolicy: Sendable {
    package let deny: HomebrewLocalUpdateDenyProjection
    let launchGuard: PolicyLaunchGuard?
    package let admits: @Sendable ([HomebrewPackageReferenceV1]) -> Bool

    package init(
        deny: HomebrewLocalUpdateDenyProjection,
        launchGuard: PolicyLaunchGuard? = nil,
        admits: @escaping @Sendable ([HomebrewPackageReferenceV1]) -> Bool
    ) {
        self.deny = deny
        self.launchGuard = launchGuard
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
        self.init(deny: deny, launchGuard: context.launchGuard) { references in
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
    // Nil means a verified fleet refusal, not a missing or unreadable policy.
    private let localAdmission: @Sendable () async throws -> HomebrewLocalUpdatePolicy?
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
        localAdmission = {
            let context = try await policyProvider.enforcementContext()
            // Native update can reinstall or migrate packages without a versioned plan.
            guard context.localHomebrewWrites != .deny else { return nil }
            guard context.versionCeilings == nil else { throw PolicyLaunchGuard.Refusal.packageDenied }
            guard let policy = HomebrewLocalUpdatePolicy(context: context) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            return policy
        }
        self.stateCollector = stateCollector
        self.updater = updater
        self.invocationGate = invocationGate
        self.reportLatch = reportLatch
    }

    package init(
        policy: @escaping @Sendable () async throws -> HomebrewLocalUpdatePolicy,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        updater: any HomebrewLocalUpdateRunning,
        invocationGate: any HomebrewContainmentInvocationGating,
        reportLatch: any HomebrewContainmentReportLatching = VolatileHomebrewContainmentReportLatch()
    ) {
        localAdmission = { try await policy() }
        self.stateCollector = stateCollector
        self.updater = updater
        self.invocationGate = invocationGate
        self.reportLatch = reportLatch
    }

    package func run() async throws -> HomebrewContainmentExecutionResult {
        let lease = try invocationGate.acquire()
        defer { lease.release() }
        if let pending = try reportLatch.pendingReport() {
            return HomebrewContainmentExecutionResult(pendingReport: pending)
        }
        do {
            guard try await localAdmission() != nil else { return .fleetLocalWritesRefusal }
        } catch PolicyLaunchGuard.Refusal.packageDenied {
            return HomebrewContainmentExecutionResult(outcome: .targetDenied, report: nil)
        } catch {
            return HomebrewContainmentExecutionResult(outcome: .policyUnavailableOrCorrupt, report: nil)
        }
        let before: HomebrewAuthoritativePackageState
        do {
            before = try await stateCollector.collect()
        } catch {
            // Without a before state no appearing package could be checked.
            return HomebrewContainmentExecutionResult(outcome: .predictionUnavailableOrAmbiguous, report: nil)
        }
        do {
            // Policy refresh may publish a deny while collection is in progress.
            guard let latest = try await localAdmission() else { return .fleetLocalWritesRefusal }
            let outcome = try await update(using: latest, before: before)
            return HomebrewContainmentExecutionResult(outcome: outcome, report: nil)
        } catch PolicyLaunchGuard.Refusal.localWritesDenied {
            return .fleetLocalWritesRefusal
        } catch PolicyLaunchGuard.Refusal.packageDenied {
            return HomebrewContainmentExecutionResult(outcome: .targetDenied, report: nil)
        } catch {
            return HomebrewContainmentExecutionResult(outcome: .policyUnavailableOrCorrupt, report: nil)
        }
    }

    private func update(
        using admitted: HomebrewLocalUpdatePolicy,
        before: HomebrewAuthoritativePackageState
    ) async throws -> HomebrewContainmentOutcomeV1 {
        var childSucceeded = true
        do {
            try await updater.runLocalUpdate(deny: admitted.deny, launchGuard: admitted.launchGuard)
        } catch let refusal as PolicyLaunchGuard.Refusal {
            // No child started. Other errors still require post-state containment.
            throw refusal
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
