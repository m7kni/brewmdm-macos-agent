import BrewMDMPolicy
import BrewMDMProtocol
import Foundation

package enum UpgradeSafetyStatusDeliveryOutcome: Equatable, Sendable {
    case accepted(UpgradeSafetyReceiptV1, replayed: Bool)
    case conflict
    case expired
}

/// The server answers its polls but not this status.
package struct UpgradeSafetyStatusRefusedError: Error {
    package init() {}
}

package protocol UpgradeSafetyStatusReporting: Sendable {
    func reportUpgradeSafetyStatus(_ body: Data) async throws -> UpgradeSafetyStatusDeliveryOutcome
}

package struct HomebrewUpgradeSafetyProceedToken: Equatable, Sendable {
    package let observedBlockingProcesses: [UpgradeSafetyObservedBlockingProcessV1]
    package let deadlineForced: Bool

    package init(
        observedBlockingProcesses: [UpgradeSafetyObservedBlockingProcessV1],
        deadlineForced: Bool
    ) {
        self.observedBlockingProcesses = observedBlockingProcesses
        self.deadlineForced = deadlineForced
    }
}

package enum HomebrewUpgradeSafetyDecision: Equatable, Sendable {
    case proceed(HomebrewUpgradeSafetyProceedToken?)
    case deferred(retryAfterSeconds: UInt64, offerInvalidated: Bool)
}

package enum HomebrewUpgradeSafetyClosureReason: Equatable, Sendable {
    case supersededPolicyChanged
    case cancelledRequirementRemoved
    case supersededOperationInvalidated

    var protocolState: UpgradeSafetyStateV1 {
        switch self {
        case .supersededPolicyChanged: .supersededPolicyChanged
        case .cancelledRequirementRemoved: .cancelledRequirementRemoved
        case .supersededOperationInvalidated: .supersededOperationInvalidated
        }
    }
}

package protocol HomebrewUpgradeSafetyGating: Sendable {
    func evaluateBeforePreflight(
        operation: HomebrewContainmentRemoteOperation,
        policy: PolicyEnforcementContext
    ) async -> HomebrewUpgradeSafetyDecision

    func finalLiveRecheckBeforeStart(
        operation: HomebrewContainmentRemoteOperation,
        policy: PolicyEnforcementContext
    ) async -> HomebrewUpgradeSafetyDecision

    func recordOperationStarted(
        operation: HomebrewContainmentRemoteOperation,
        acceptedAt: UInt64,
        observedBlockingProcesses: [UpgradeSafetyObservedBlockingProcessV1]
    ) async

    func expireUnstartedOffer(_ operation: HomebrewContainmentRemoteOperation) async -> Bool

    func closeOfferIfActive(
        operation: HomebrewContainmentRemoteOperation,
        currentPolicy: PolicyEnforcementContext?,
        fallbackReason: HomebrewUpgradeSafetyClosureReason
    ) async
}

package protocol HomebrewRemoteUpgradeSafetyDraining: Sendable {
    func drainPendingDeliveries() async -> Bool
    func syncPolicy(_ policy: PolicyEnforcementContext) async
}

package struct NoUpgradeSafetyDrainer: HomebrewRemoteUpgradeSafetyDraining {
    package init() {}
    package func drainPendingDeliveries() async -> Bool { true }
    package func syncPolicy(_: PolicyEnforcementContext) async {}
}

/// Coordinates endpoint upgrade-safety deferral, durable local state, control-plane
/// status reporting, and read-only companion projections.
package actor UpgradeSafetyDeferralCoordinator:
    HomebrewUpgradeSafetyGating,
    HomebrewRemoteUpgradeSafetyDraining
{
    let evaluator: UpgradeSafetyDeferralEvaluator
    let detector: any UpgradeSafetyBlockingProcessDetecting
    let store: any UpgradeSafetyDeferralPersisting
    let reporter: any UpgradeSafetyStatusReporting
    let now: @Sendable () -> UInt64
    let localMinuteOfDay: @Sendable (UInt64, String) -> UInt64?
    let makeDeferralID: @Sendable () -> UUID
    let makePresentationID: @Sendable () -> UUID
    private let statusRefusals = HomebrewReportRefusals()

    package init(
        retrySeconds: UInt64 = UInt64(
            HomebrewContainmentRuntimeLimitsV1.scheduledReconciliationCadenceSeconds
        ),
        detector: any UpgradeSafetyBlockingProcessDetecting,
        store: any UpgradeSafetyDeferralPersisting,
        reporter: any UpgradeSafetyStatusReporting,
        now: @escaping @Sendable () -> UInt64 = {
            let seconds = Date().timeIntervalSince1970
            return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
        },
        localMinuteOfDay: @escaping @Sendable (UInt64, String) -> UInt64? =
            UpgradeSafetyTimeZoneClock.minuteOfDay,
        makeDeferralID: @escaping @Sendable () -> UUID = UUID.init,
        makePresentationID: @escaping @Sendable () -> UUID = UUID.init
    ) {
        evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: retrySeconds)
        self.detector = detector
        self.store = store
        self.reporter = reporter
        self.now = now
        self.localMinuteOfDay = localMinuteOfDay
        self.makeDeferralID = makeDeferralID
        self.makePresentationID = makePresentationID
    }

    package func companionProjections() -> [UpgradeSafetyCompanionProjection] {
        guard let state = try? store.load() else { return [] }
        return state.companionProjections(now: clampedNow())
    }

    package func drainPendingDeliveries() async -> Bool {
        var state: UpgradeSafetyDeferralStoreState
        do {
            state = try store.load() ?? UpgradeSafetyDeferralStoreState()
        } catch {
            return false
        }
        while let pending = state.pendingDeliveries.first {
            do {
                let outcome = try await deliver(pending.wireBytes)
                switch outcome {
                case .accepted, .expired:
                    state.pendingDeliveries.removeFirst()
                case .conflict:
                    state.pendingDeliveries.removeFirst()
                    markChainConflictExhausted(deferralID: pending.deferralID, in: &state)
                }
                try store.save(state)
            } catch {
                return false
            }
        }
        return true
    }

    /// A status refused often enough over time is dropped like a conflict,
    /// so that it cannot hold up every later offer.
    private func deliver(_ status: Data) async throws -> UpgradeSafetyStatusDeliveryOutcome {
        do {
            return try await reporter.reportUpgradeSafetyStatus(status)
        } catch is UpgradeSafetyStatusRefusedError
            where statusRefusals.refused(status.base64EncodedString(), at: now())
        {
            return .conflict
        }
    }

    package func syncPolicy(_ policy: PolicyEnforcementContext) async {
        guard var state = try? store.load() else { return }
        let timestamp = clampedNow()
        var mutated = false
        for (key, existing) in state.requirements {
            let match = Self.matchingPackage(
                kind: existing.packageKind,
                identity: existing.packageIdentity,
                in: policy.upgradeSafety
            )
            guard let (entry, quietHours) = match,
                  entry.upgradeRequirementId == existing.upgradeRequirementID
            else {
                if let chain = existing.activeChain {
                    _ = appendClosure(
                        chain: chain,
                        reason: .cancelledRequirementRemoved,
                        observedAt: timestamp,
                        in: &state
                    )
                }
                state.requirements.removeValue(forKey: key)
                mutated = true
                continue
            }
            let newDigest = Self.semanticDigest(entry: entry, quietHours: quietHours)
            if newDigest != existing.semanticDigest {
                var updated = existing
                if let chain = updated.activeChain {
                    _ = appendClosure(
                        chain: chain,
                        reason: .supersededPolicyChanged,
                        observedAt: timestamp,
                        in: &state
                    )
                    updated.activeChain = nil
                }
                // The old timestamp belongs to the previous semantics, even if the
                // requirement ID and notify-then-proceed behaviour have not changed.
                updated.notificationGraceStartedAt = nil
                updated.targetVersion = entry.targetVersion
                updated.deadlineAt = entry.deadlineAt
                updated.semanticDigest = newDigest
                if entry.deadlineAt == nil { updated.deadlineDisposition = .notReached }
                state.requirements[key] = updated
                mutated = true
            }
        }
        if mutated {
            try? store.save(state)
            _ = await drainPendingDeliveries()
        }
    }

    package func evaluateBeforePreflight(
        operation: HomebrewContainmentRemoteOperation,
        policy: PolicyEnforcementContext
    ) async -> HomebrewUpgradeSafetyDecision {
        guard operation.operation == .upgrade,
              let (entry, quietHours) = Self.matchingPackage(
                target: operation.target,
                in: policy.upgradeSafety
              )
        else { return .proceed(nil) }

        guard await drainPendingDeliveries() else { return failClosedDecision() }
        var state: UpgradeSafetyDeferralStoreState
        do {
            state = try store.load() ?? UpgradeSafetyDeferralStoreState()
        } catch {
            return failClosedDecision()
        }

        let context = UpgradeSafetyEvaluationContext(
            key: Self.requirementKey(for: operation.target),
            entry: entry,
            quietHours: quietHours,
            target: operation.target,
            leaseExpiresAt: operation.leaseExpiresAt,
            observedAt: clampedNow()
        )
        if let leaseExpiresAt = context.leaseExpiresAt, context.observedAt >= leaseExpiresAt {
            return expiredOfferDecision
        }
        let binding = Self.makeBinding(operation: operation, policy: policy, entry: entry)
        guard var chain = await ensureActiveChain(
            context: context,
            binding: binding,
            state: &state
        ) else { return failClosedDecision() }

        if chain.conflictExhausted {
            return .deferred(
                retryAfterSeconds: retryWaitSeconds(
                    now: context.observedAt,
                    nextEvaluationAt: nil,
                    deadlineAt: entry.deadlineAt,
                    leaseExpiresAt: context.leaseExpiresAt
                ),
                offerInvalidated: false
            )
        }
        if chain.lastState == .deadlineForced {
            return await evaluateDeadlineForcedState(context: context, chain: &chain, state: &state)
        }
        if let waitDecision = await checkPreEvaluationWait(
            context: context,
            chain: &chain,
            state: &state
        ) {
            return waitDecision
        }
        return await evaluateFromEvaluatingState(context: context, chain: &chain, state: &state)
    }

    package func finalLiveRecheckBeforeStart(
        operation: HomebrewContainmentRemoteOperation,
        policy: PolicyEnforcementContext
    ) async -> HomebrewUpgradeSafetyDecision {
        guard operation.operation == .upgrade,
              let (entry, quietHours) = Self.matchingPackage(
                target: operation.target,
                in: policy.upgradeSafety
              )
        else { return .proceed(nil) }

        guard await drainPendingDeliveries() else { return failClosedDecision() }
        var state: UpgradeSafetyDeferralStoreState
        do {
            state = try store.load() ?? UpgradeSafetyDeferralStoreState()
        } catch {
            return failClosedDecision()
        }

        let context = UpgradeSafetyEvaluationContext(
            key: Self.requirementKey(for: operation.target),
            entry: entry,
            quietHours: quietHours,
            target: operation.target,
            leaseExpiresAt: operation.leaseExpiresAt,
            observedAt: clampedNow()
        )
        if let leaseExpiresAt = context.leaseExpiresAt, context.observedAt >= leaseExpiresAt {
            return expiredOfferDecision
        }
        let binding = Self.makeBinding(operation: operation, policy: policy, entry: entry)
        guard var chain = state.requirements[context.key]?.activeChain,
              chain.binding == binding,
              !chain.conflictExhausted
        else { return failClosedDecision() }

        switch chain.lastState {
        case .deadlineForced:
            return await evaluateDeadlineForcedState(context: context, chain: &chain, state: &state)
        case .ready:
            return await recheckReadyState(context: context, chain: &chain, state: &state)
        default:
            return failClosedDecision()
        }
    }

    package func recordOperationStarted(
        operation: HomebrewContainmentRemoteOperation,
        acceptedAt: UInt64,
        observedBlockingProcesses: [UpgradeSafetyObservedBlockingProcessV1]
    ) async {
        guard operation.operation == .upgrade,
              var state = try? store.load()
        else { return }
        let key = Self.requirementKey(for: operation.target)
        guard var record = state.requirements[key],
              let chain = record.activeChain,
              Self.matchesOperation(chain.binding, operation: operation),
              chain.lastState == .ready || chain.lastState == .deadlineForced
        else { return }

        let timestamp = clampedNow()
        let sortedBlockers = observedBlockingProcesses.sorted { $0.value < $1.value }
        let input = UpgradeSafetyStatusInput(
            deferralID: chain.deferralID,
            sequence: chain.sequence + 1,
            previousStatusDigest: chain.lastStatusDigest,
            binding: chain.binding,
            deadlineDisposition: chain.deadlineDisposition,
            state: .started,
            deferralCount: chain.deferralCount,
            observedBlockingProcesses: sortedBlockers,
            observedAt: timestamp,
            nextEvaluationAt: nil,
            notificationGraceStartedAt: chain.notificationGraceStartedAt,
            operationStartReceiptAcceptedAt: acceptedAt
        )
        guard let encoded = try? UpgradeSafetyStatusWireEncoder.encode(input) else { return }
        state.pendingDeliveries.append(UpgradeSafetyPendingDelivery(
            deferralID: encoded.status.deferralId,
            sequence: encoded.status.sequence,
            state: encoded.status.state,
            statusDigest: encoded.status.statusDigest,
            wireBytes: encoded.wireBytes
        ))
        if chain.deadlineDisposition == .forced {
            record.activeChain = nil
            record.lastState = .started
            record.deadlineDisposition = .forced
            record.lastObservedBlockingProcessCount = UInt64(sortedBlockers.count)
            record.lastObservedAt = timestamp
            record.nextLocalEvaluationAt = nil
            state.requirements[key] = record
        } else {
            state.requirements.removeValue(forKey: key)
        }
        try? store.save(state)
        _ = await drainPendingDeliveries()
    }

    // Expiry closes the deferral only once the adapter has identified a received-only journal.
    // A start replay must not report an accepted or unknown start as an invalidated offer.
    private var expiredOfferDecision: HomebrewUpgradeSafetyDecision {
        .deferred(
            retryAfterSeconds: OperationTransportLimitsV1.recoveryPollSeconds,
            offerInvalidated: true
        )
    }

    package func expireUnstartedOffer(_ operation: HomebrewContainmentRemoteOperation) async -> Bool {
        do {
            guard var state = try store.load() else { return true }
            let key = Self.requirementKey(for: operation.target)
            guard var record = state.requirements[key],
                  let chain = record.activeChain,
                  Self.matchesOperation(chain.binding, operation: operation)
            else { return true }
            _ = appendClosure(
                chain: chain,
                reason: .supersededOperationInvalidated,
                observedAt: clampedNow(),
                in: &state
            )
            record.activeChain = nil
            state.requirements[key] = record
            try store.save(state)
        } catch {
            return false
        }
        _ = await drainPendingDeliveries()
        return true
    }

    package func closeOfferIfActive(
        operation: HomebrewContainmentRemoteOperation,
        currentPolicy: PolicyEnforcementContext?,
        fallbackReason: HomebrewUpgradeSafetyClosureReason
    ) async {
        guard operation.operation == .upgrade,
              var state = try? store.load()
        else { return }
        let key = Self.requirementKey(for: operation.target)
        guard var record = state.requirements[key],
              let chain = record.activeChain,
              Self.matchesOperation(chain.binding, operation: operation)
        else { return }

        let reason = Self.closureReason(
            for: operation.target,
            record: record,
            currentPolicy: currentPolicy,
            fallbackReason: fallbackReason
        )
        _ = appendClosure(chain: chain, reason: reason, observedAt: clampedNow(), in: &state)
        if reason == .cancelledRequirementRemoved {
            state.requirements.removeValue(forKey: key)
        } else {
            record.activeChain = nil
            state.requirements[key] = record
        }
        try? store.save(state)
        _ = await drainPendingDeliveries()
    }
}
