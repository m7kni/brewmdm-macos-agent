import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation

struct UpgradeSafetyEvaluationContext {
    let key: String
    let entry: EffectivePolicyEnvelopeV2UpgradeSafetyPackage
    let quietHours: EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours
    let target: HomebrewPackageReferenceV1
    let leaseExpiresAt: UInt64?
    let observedAt: UInt64
}

struct UpgradeSafetyPendingTransition {
    let state: UpgradeSafetyStateV1
    let deadlineDisposition: UpgradeSafetyDeadlineDispositionV1
    let deferralCount: UInt64
    let observedBlockingProcesses: [UpgradeSafetyObservedBlockingProcessV1]?
    let wireNextEvaluationAt: UInt64?
    let localNextEvaluationAt: UInt64?
    let notificationGraceStartedAt: UInt64?
    let observedAt: UInt64
}

struct UpgradeSafetyCarryover {
    let sameRequirement: Bool
    let deferralCount: UInt64
    let deadlineDisposition: UpgradeSafetyDeadlineDispositionV1
    let notificationGraceStartedAt: UInt64?
}

extension UpgradeSafetyDeferralCoordinator {
    func failClosedDecision() -> HomebrewUpgradeSafetyDecision {
        .deferred(retryAfterSeconds: evaluator.retrySeconds, offerInvalidated: false)
    }

    func handleExpiredOffer(
        key: String,
        binding: UpgradeSafetyOfferBinding,
        observedAt: UInt64,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        if var record = state.requirements[key],
           let chain = record.activeChain,
           chain.binding == binding
        {
            _ = appendClosure(
                chain: chain,
                reason: .supersededOperationInvalidated,
                observedAt: observedAt,
                in: &state
            )
            record.activeChain = nil
            state.requirements[key] = record
            do {
                try store.save(state)
            } catch {
                return failClosedDecision()
            }
            _ = await drainPendingDeliveries()
        }
        return .deferred(
            retryAfterSeconds: OperationTransportLimitsV1.recoveryPollSeconds,
            offerInvalidated: true
        )
    }

    func ensureActiveChain(
        context: UpgradeSafetyEvaluationContext,
        binding: UpgradeSafetyOfferBinding,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> UpgradeSafetyActiveChainRecord? {
        if let existing = state.requirements[context.key],
           let chain = existing.activeChain,
           chain.binding == binding
        {
            return chain
        }

        let digest = Self.semanticDigest(entry: context.entry, quietHours: context.quietHours)
        var existingRecord = state.requirements[context.key]
        if let staleChain = existingRecord?.activeChain {
            let reason = Self.staleChainClosureReason(
                existingRecord: existingRecord,
                entry: context.entry,
                semanticDigest: digest
            )
            _ = appendClosure(
                chain: staleChain,
                reason: reason,
                observedAt: context.observedAt,
                in: &state
            )
            existingRecord?.activeChain = nil
        }

        let carryover = Self.carryoverState(
            existingRecord: existingRecord,
            entry: context.entry,
            semanticDigest: digest
        )
        guard carryover.deferralCount <= UpgradeSafetyLimitsV1.maximumDeferralCount else {
            return nil
        }
        let deferralID = makeDeferralID().uuidString.lowercased()
        let input = UpgradeSafetyStatusInput(
            deferralID: deferralID,
            sequence: 0,
            previousStatusDigest: nil,
            binding: binding,
            deadlineDisposition: carryover.deadlineDisposition,
            state: .evaluating,
            deferralCount: carryover.deferralCount,
            observedBlockingProcesses: nil,
            observedAt: context.observedAt,
            nextEvaluationAt: nil,
            notificationGraceStartedAt: carryover.notificationGraceStartedAt,
            operationStartReceiptAcceptedAt: nil
        )
        guard let encoded = try? UpgradeSafetyStatusWireEncoder.encode(input) else { return nil }
        let chain = UpgradeSafetyActiveChainRecord(
            deferralID: deferralID,
            binding: binding,
            sequence: 0,
            lastState: .evaluating,
            lastStatusDigest: encoded.status.statusDigest,
            deadlineDisposition: carryover.deadlineDisposition,
            deferralCount: carryover.deferralCount,
            notificationGraceStartedAt: carryover.notificationGraceStartedAt,
            nextLocalEvaluationAt: nil,
            lastObservedBlockingProcesses: nil,
            lastObservedAt: context.observedAt,
            conflictExhausted: false
        )
        let presentationID = carryover.sameRequirement
            ? (existingRecord?.presentationID ?? makePresentationID())
            : makePresentationID()
        let preservedState = carryover.sameRequirement
            ? (existingRecord?.lastState ?? .evaluating)
            : .evaluating
        state.requirements[context.key] = UpgradeSafetyRequirementRecord(
            presentationID: presentationID,
            packageKind: binding.package.kind,
            packageIdentity: binding.package.identity,
            targetVersion: context.entry.targetVersion,
            upgradeRequirementID: context.entry.upgradeRequirementId,
            semanticDigest: digest,
            deadlineAt: context.entry.deadlineAt,
            deadlineDisposition: carryover.deadlineDisposition,
            deferralCount: carryover.deferralCount,
            notificationGraceStartedAt: carryover.notificationGraceStartedAt,
            lastState: preservedState,
            lastObservedBlockingProcessCount: existingRecord?.lastObservedBlockingProcessCount,
            lastObservedAt: context.observedAt,
            nextLocalEvaluationAt: existingRecord?.nextLocalEvaluationAt,
            activeChain: chain
        )
        state.pendingDeliveries.append(UpgradeSafetyPendingDelivery(
            deferralID: encoded.status.deferralId,
            sequence: encoded.status.sequence,
            state: encoded.status.state,
            statusDigest: encoded.status.statusDigest,
            wireBytes: encoded.wireBytes
        ))
        do { try store.save(state) } catch { return nil }
        guard await drainPendingDeliveries(), let refreshed = try? store.load() else { return nil }
        state = refreshed
        return state.requirements[context.key]?.activeChain
    }

    func checkPreEvaluationWait(
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision? {
        if chain.lastState == .evaluating { return nil }

        let deadlineReached = context.entry.deadlineAt.map { context.observedAt >= $0 } ?? false
        if chain.lastState == .notificationGrace {
            let graceEnd = graceEndTimestamp(start: chain.notificationGraceStartedAt ?? context.observedAt)
            if !deadlineReached, context.observedAt < graceEnd {
                let minute = localMinuteOfDay(context.observedAt, context.quietHours.timeZone)
                if let disposition = try? evaluator.evaluate(
                    policy: context.entry,
                    quietHours: context.quietHours,
                    target: context.target,
                    now: context.observedAt,
                    localMinuteOfDay: minute,
                    notificationGraceStartedAt: chain.notificationGraceStartedAt,
                    detector: detector
                ), case .notificationGrace = disposition {
                    let wait = retryWaitSeconds(
                        now: context.observedAt,
                        nextEvaluationAt: graceEnd,
                        deadlineAt: context.entry.deadlineAt,
                        leaseExpiresAt: context.leaseExpiresAt
                    )
                    return .deferred(retryAfterSeconds: wait, offerInvalidated: false)
                }
            }
        } else if chain.lastState != .ready,
                  !deadlineReached,
                  let nextEval = chain.nextLocalEvaluationAt,
                  context.observedAt < nextEval
        {
            let wait = retryWaitSeconds(
                now: context.observedAt,
                nextEvaluationAt: nextEval,
                deadlineAt: context.entry.deadlineAt,
                leaseExpiresAt: context.leaseExpiresAt
            )
            return .deferred(retryAfterSeconds: wait, offerInvalidated: false)
        }

        let moved = await appendAndDeliver(
            key: context.key,
            chain: &chain,
            transition: UpgradeSafetyPendingTransition(
                state: .evaluating,
                deadlineDisposition: chain.deadlineDisposition,
                deferralCount: chain.deferralCount,
                observedBlockingProcesses: nil,
                wireNextEvaluationAt: nil,
                localNextEvaluationAt: nil,
                notificationGraceStartedAt: chain.notificationGraceStartedAt,
                observedAt: context.observedAt
            ),
            state: &state
        )
        return moved ? nil : failClosedDecision()
    }

    func evaluateFromEvaluatingState(
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        let minute = localMinuteOfDay(context.observedAt, context.quietHours.timeZone)
        let disposition: UpgradeSafetyDeferralDisposition
        do {
            disposition = try evaluator.evaluate(
                policy: context.entry,
                quietHours: context.quietHours,
                target: context.target,
                now: context.observedAt,
                localMinuteOfDay: minute,
                notificationGraceStartedAt: chain.notificationGraceStartedAt,
                detector: detector
            )
        } catch {
            return failClosedDecision()
        }
        return await applyDisposition(disposition, context: context, chain: &chain, state: &state)
    }

    func recheckReadyState(
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        let minute = localMinuteOfDay(context.observedAt, context.quietHours.timeZone)
        let disposition: UpgradeSafetyDeferralDisposition
        do {
            disposition = try evaluator.evaluate(
                policy: context.entry,
                quietHours: context.quietHours,
                target: context.target,
                now: context.observedAt,
                localMinuteOfDay: minute,
                notificationGraceStartedAt: chain.notificationGraceStartedAt,
                detector: detector
            )
        } catch {
            return failClosedDecision()
        }
        if case .ready(let blockers) = disposition {
            return .proceed(HomebrewUpgradeSafetyProceedToken(
                observedBlockingProcesses: blockers.map {
                    UpgradeSafetyObservedBlockingProcessV1(value: $0)
                },
                deadlineForced: false
            ))
        }
        let moved = await appendAndDeliver(
            key: context.key,
            chain: &chain,
            transition: UpgradeSafetyPendingTransition(
                state: .evaluating,
                deadlineDisposition: chain.deadlineDisposition,
                deferralCount: chain.deferralCount,
                observedBlockingProcesses: nil,
                wireNextEvaluationAt: nil,
                localNextEvaluationAt: nil,
                notificationGraceStartedAt: chain.notificationGraceStartedAt,
                observedAt: context.observedAt
            ),
            state: &state
        )
        guard moved else { return failClosedDecision() }
        return await applyDisposition(disposition, context: context, chain: &chain, state: &state)
    }

    func evaluateDeadlineForcedState(
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        let configured = context.entry.blockingProcesses.map(\.value)
        let running: [String]
        if configured.isEmpty {
            running = []
        } else {
            do {
                let detected = try detector.runningBundleIdentifiers(configured)
                let expected = Set(configured)
                guard detected == detected.sorted(),
                      Set(detected).count == detected.count,
                      Set(detected).isSubset(of: expected)
                else { throw UpgradeSafetyDeferralError.detectionUnavailable }
                running = detected
            } catch {
                let sum = context.observedAt.addingReportingOverflow(evaluator.retrySeconds)
                let nextEval = clampedNextEvaluation(
                    sum.overflow ? UInt64.max : sum.partialValue,
                    observedAt: context.observedAt
                )
                _ = await appendAndDeliver(
                    key: context.key,
                    chain: &chain,
                    transition: UpgradeSafetyPendingTransition(
                        state: .deadlineBlockedDetectionUnavailable,
                        deadlineDisposition: .forced,
                        deferralCount: chain.deferralCount,
                        observedBlockingProcesses: nil,
                        wireNextEvaluationAt: nextEval,
                        localNextEvaluationAt: nextEval,
                        notificationGraceStartedAt: chain.notificationGraceStartedAt,
                        observedAt: context.observedAt
                    ),
                    state: &state
                )
                let wait = retryWaitSeconds(
                    now: context.observedAt,
                    nextEvaluationAt: nextEval,
                    deadlineAt: context.entry.deadlineAt,
                    leaseExpiresAt: context.leaseExpiresAt
                )
                return .deferred(retryAfterSeconds: wait, offerInvalidated: false)
            }
        }
        return .proceed(HomebrewUpgradeSafetyProceedToken(
            observedBlockingProcesses: running.map {
                UpgradeSafetyObservedBlockingProcessV1(value: $0)
            },
            deadlineForced: true
        ))
    }

    func appendAndDeliver(
        key: String,
        chain: inout UpgradeSafetyActiveChainRecord,
        transition: UpgradeSafetyPendingTransition,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> Bool {
        guard UpgradeSafetyProtocolV1.validTransition(from: chain.lastState, to: transition.state),
              chain.sequence < UpgradeSafetyLimitsV1.maximumStatusSequence
        else { return false }

        let input = UpgradeSafetyStatusInput(
            deferralID: chain.deferralID,
            sequence: chain.sequence + 1,
            previousStatusDigest: chain.lastStatusDigest,
            binding: chain.binding,
            deadlineDisposition: transition.deadlineDisposition,
            state: transition.state,
            deferralCount: transition.deferralCount,
            observedBlockingProcesses: transition.observedBlockingProcesses,
            observedAt: transition.observedAt,
            nextEvaluationAt: transition.wireNextEvaluationAt,
            notificationGraceStartedAt: transition.notificationGraceStartedAt,
            operationStartReceiptAcceptedAt: nil
        )
        guard let encoded = try? UpgradeSafetyStatusWireEncoder.encode(input) else { return false }
        chain.sequence = encoded.status.sequence
        chain.lastState = encoded.status.state
        chain.lastStatusDigest = encoded.status.statusDigest
        chain.deadlineDisposition = encoded.status.deadlineDisposition
        chain.deferralCount = encoded.status.deferralCount
        chain.notificationGraceStartedAt = encoded.status.notificationGraceStartedAt
        chain.nextLocalEvaluationAt = transition.localNextEvaluationAt
        chain.lastObservedBlockingProcesses = transition.observedBlockingProcesses
        chain.lastObservedAt = transition.observedAt

        if var record = state.requirements[key] {
            record.activeChain = chain
            record.deadlineDisposition = chain.deadlineDisposition
            record.deferralCount = chain.deferralCount
            record.notificationGraceStartedAt = chain.notificationGraceStartedAt
            if transition.state != .evaluating {
                record.lastState = chain.lastState
                record.lastObservedBlockingProcessCount = transition.observedBlockingProcesses.map {
                    UInt64($0.count)
                }
                record.nextLocalEvaluationAt = chain.nextLocalEvaluationAt
            }
            record.lastObservedAt = chain.lastObservedAt
            state.requirements[key] = record
        }
        state.pendingDeliveries.append(UpgradeSafetyPendingDelivery(
            deferralID: encoded.status.deferralId,
            sequence: encoded.status.sequence,
            state: encoded.status.state,
            statusDigest: encoded.status.statusDigest,
            wireBytes: encoded.wireBytes
        ))
        do { try store.save(state) } catch { return false }
        guard await drainPendingDeliveries(), let refreshed = try? store.load() else { return false }
        state = refreshed
        if let updatedChain = state.requirements[key]?.activeChain {
            chain = updatedChain
        }
        return !chain.conflictExhausted
    }

    func appendClosure(
        chain: UpgradeSafetyActiveChainRecord,
        reason: HomebrewUpgradeSafetyClosureReason,
        observedAt: UInt64,
        in state: inout UpgradeSafetyDeferralStoreState
    ) -> Bool {
        let targetState = reason.protocolState
        guard UpgradeSafetyProtocolV1.validTransition(from: chain.lastState, to: targetState),
              chain.sequence < UpgradeSafetyLimitsV1.maximumStatusSequence
        else { return false }
        let input = UpgradeSafetyStatusInput(
            deferralID: chain.deferralID,
            sequence: chain.sequence + 1,
            previousStatusDigest: chain.lastStatusDigest,
            binding: chain.binding,
            deadlineDisposition: chain.deadlineDisposition,
            state: targetState,
            deferralCount: chain.deferralCount,
            observedBlockingProcesses: nil,
            observedAt: observedAt,
            nextEvaluationAt: nil,
            notificationGraceStartedAt: chain.notificationGraceStartedAt,
            operationStartReceiptAcceptedAt: nil
        )
        guard let encoded = try? UpgradeSafetyStatusWireEncoder.encode(input) else { return false }
        state.pendingDeliveries.append(UpgradeSafetyPendingDelivery(
            deferralID: encoded.status.deferralId,
            sequence: encoded.status.sequence,
            state: encoded.status.state,
            statusDigest: encoded.status.statusDigest,
            wireBytes: encoded.wireBytes
        ))
        return true
    }

    func markChainConflictExhausted(
        deferralID: String,
        in state: inout UpgradeSafetyDeferralStoreState
    ) {
        for (key, var record) in state.requirements {
            if var chain = record.activeChain, chain.deferralID == deferralID {
                chain.conflictExhausted = true
                record.activeChain = chain
                state.requirements[key] = record
            }
        }
    }

    func clampedNow() -> UInt64 {
        min(now(), UpgradeSafetyLimitsV1.maximumUnixSeconds)
    }

    func clampedNextEvaluation(_ candidate: UInt64, observedAt: UInt64) -> UInt64 {
        let minimum = observedAt < UpgradeSafetyLimitsV1.maximumUnixSeconds
            ? observedAt + 1
            : UpgradeSafetyLimitsV1.maximumUnixSeconds
        return min(max(candidate, minimum), UpgradeSafetyLimitsV1.maximumUnixSeconds)
    }

    func graceEndTimestamp(start: UInt64) -> UInt64 {
        let sum = start.addingReportingOverflow(
            UpgradeSafetyPolicyLimitsV2.notifyThenProceedGraceSeconds
        )
        return sum.overflow ? UInt64.max : sum.partialValue
    }

    func retryWaitSeconds(
        now: UInt64,
        nextEvaluationAt: UInt64?,
        deadlineAt: UInt64?,
        leaseExpiresAt: UInt64?
    ) -> UInt64 {
        var candidates: [UInt64] = [evaluator.retrySeconds]
        for target in [nextEvaluationAt, deadlineAt, leaseExpiresAt].compactMap({ $0 }) where target > now {
            candidates.append(target - now)
        }
        return max(1, candidates.min() ?? evaluator.retrySeconds)
    }
}

private extension UpgradeSafetyDeferralCoordinator {
    func applyDisposition(
        _ disposition: UpgradeSafetyDeferralDisposition,
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        switch disposition {
        case .ready(let blockers):
            return await applyProceedDisposition(
                blockers: blockers,
                deadlineForced: false,
                context: context,
                chain: &chain,
                state: &state
            )
        case .deadlineForced(let blockers):
            return await applyProceedDisposition(
                blockers: blockers,
                deadlineForced: true,
                context: context,
                chain: &chain,
                state: &state
            )
        case .deferred(let blockers, let nextEval):
            return await applyBlockingDeferral(
                blockers: blockers,
                nextEval: nextEval,
                context: context,
                chain: &chain,
                state: &state
            )
        case .deferredQuietHours(let blockers, let nextLocalEval):
            return await applyQuietHoursDeferral(
                blockers: blockers,
                nextLocalEval: nextLocalEval,
                context: context,
                chain: &chain,
                state: &state
            )
        case .notificationGrace(let blockers, let graceEnd):
            return await applyNotificationGrace(
                blockers: blockers,
                graceEnd: graceEnd,
                context: context,
                chain: &chain,
                state: &state
            )
        case .detectionUnavailable(let nextEval, let deadlineBlocked):
            return await applyDetectionUnavailable(
                nextEval: nextEval,
                deadlineBlocked: deadlineBlocked,
                context: context,
                chain: &chain,
                state: &state
            )
        }
    }

    func applyProceedDisposition(
        blockers: [String],
        deadlineForced: Bool,
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        let observed = blockers.map { UpgradeSafetyObservedBlockingProcessV1(value: $0) }
        let delivered = await appendAndDeliver(
            key: context.key,
            chain: &chain,
            transition: UpgradeSafetyPendingTransition(
                state: deadlineForced ? .deadlineForced : .ready,
                deadlineDisposition: deadlineForced ? .forced : chain.deadlineDisposition,
                deferralCount: chain.deferralCount,
                observedBlockingProcesses: observed,
                wireNextEvaluationAt: nil,
                localNextEvaluationAt: nil,
                notificationGraceStartedAt: chain.notificationGraceStartedAt,
                observedAt: context.observedAt
            ),
            state: &state
        )
        return delivered
            ? .proceed(HomebrewUpgradeSafetyProceedToken(
                observedBlockingProcesses: observed,
                deadlineForced: deadlineForced
            ))
            : failClosedDecision()
    }

    func applyBlockingDeferral(
        blockers: [String],
        nextEval: UInt64,
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        guard chain.deferralCount < UpgradeSafetyLimitsV1.maximumDeferralCount else {
            return failClosedDecision()
        }
        let boundedNext = clampedNextEvaluation(nextEval, observedAt: context.observedAt)
        let observed = blockers.map { UpgradeSafetyObservedBlockingProcessV1(value: $0) }
        _ = await appendAndDeliver(
            key: context.key,
            chain: &chain,
            transition: UpgradeSafetyPendingTransition(
                state: .deferredBlockingProcess,
                deadlineDisposition: chain.deadlineDisposition,
                deferralCount: chain.deferralCount + 1,
                observedBlockingProcesses: observed,
                wireNextEvaluationAt: boundedNext,
                localNextEvaluationAt: boundedNext,
                notificationGraceStartedAt: nil,
                observedAt: context.observedAt
            ),
            state: &state
        )
        let wait = retryWaitSeconds(
            now: context.observedAt,
            nextEvaluationAt: boundedNext,
            deadlineAt: context.entry.deadlineAt,
            leaseExpiresAt: context.leaseExpiresAt
        )
        return .deferred(retryAfterSeconds: wait, offerInvalidated: false)
    }

    func applyQuietHoursDeferral(
        blockers: [String],
        nextLocalEval: UInt64,
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        let boundedLocalNext = clampedNextEvaluation(nextLocalEval, observedAt: context.observedAt)
        let observed = blockers.map { UpgradeSafetyObservedBlockingProcessV1(value: $0) }
        _ = await appendAndDeliver(
            key: context.key,
            chain: &chain,
            transition: UpgradeSafetyPendingTransition(
                state: .deferredQuietHours,
                deadlineDisposition: chain.deadlineDisposition,
                deferralCount: chain.deferralCount,
                observedBlockingProcesses: observed,
                wireNextEvaluationAt: nil,
                localNextEvaluationAt: boundedLocalNext,
                notificationGraceStartedAt: chain.notificationGraceStartedAt,
                observedAt: context.observedAt
            ),
            state: &state
        )
        let wait = retryWaitSeconds(
            now: context.observedAt,
            nextEvaluationAt: boundedLocalNext,
            deadlineAt: context.entry.deadlineAt,
            leaseExpiresAt: context.leaseExpiresAt
        )
        return .deferred(retryAfterSeconds: wait, offerInvalidated: false)
    }

    func applyNotificationGrace(
        blockers: [String],
        graceEnd: UInt64,
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        if let existingStart = chain.notificationGraceStartedAt,
           existingStart != context.observedAt
        {
            let wait = retryWaitSeconds(
                now: context.observedAt,
                nextEvaluationAt: graceEnd,
                deadlineAt: context.entry.deadlineAt,
                leaseExpiresAt: context.leaseExpiresAt
            )
            return .deferred(retryAfterSeconds: wait, offerInvalidated: false)
        }
        let exactNext = graceEndTimestamp(start: context.observedAt)
        guard exactNext <= UpgradeSafetyLimitsV1.maximumUnixSeconds,
              exactNext > context.observedAt
        else { return failClosedDecision() }

        let observed = blockers.map { UpgradeSafetyObservedBlockingProcessV1(value: $0) }
        _ = await appendAndDeliver(
            key: context.key,
            chain: &chain,
            transition: UpgradeSafetyPendingTransition(
                state: .notificationGrace,
                deadlineDisposition: chain.deadlineDisposition,
                deferralCount: chain.deferralCount,
                observedBlockingProcesses: observed,
                wireNextEvaluationAt: exactNext,
                localNextEvaluationAt: exactNext,
                notificationGraceStartedAt: context.observedAt,
                observedAt: context.observedAt
            ),
            state: &state
        )
        let wait = retryWaitSeconds(
            now: context.observedAt,
            nextEvaluationAt: exactNext,
            deadlineAt: context.entry.deadlineAt,
            leaseExpiresAt: context.leaseExpiresAt
        )
        return .deferred(retryAfterSeconds: wait, offerInvalidated: false)
    }

    func applyDetectionUnavailable(
        nextEval: UInt64,
        deadlineBlocked: Bool,
        context: UpgradeSafetyEvaluationContext,
        chain: inout UpgradeSafetyActiveChainRecord,
        state: inout UpgradeSafetyDeferralStoreState
    ) async -> HomebrewUpgradeSafetyDecision {
        let boundedNext = clampedNextEvaluation(nextEval, observedAt: context.observedAt)
        let nextDisposition = deadlineBlocked
            ? Self.maxDeadlineDisposition(chain.deadlineDisposition, .blockedDetectionUnavailable)
            : chain.deadlineDisposition
        _ = await appendAndDeliver(
            key: context.key,
            chain: &chain,
            transition: UpgradeSafetyPendingTransition(
                state: deadlineBlocked
                    ? .deadlineBlockedDetectionUnavailable
                    : .detectionUnavailable,
                deadlineDisposition: nextDisposition,
                deferralCount: chain.deferralCount,
                observedBlockingProcesses: nil,
                wireNextEvaluationAt: boundedNext,
                localNextEvaluationAt: boundedNext,
                notificationGraceStartedAt: chain.notificationGraceStartedAt,
                observedAt: context.observedAt
            ),
            state: &state
        )
        let wait = retryWaitSeconds(
            now: context.observedAt,
            nextEvaluationAt: boundedNext,
            deadlineAt: context.entry.deadlineAt,
            leaseExpiresAt: context.leaseExpiresAt
        )
        return .deferred(retryAfterSeconds: wait, offerInvalidated: false)
    }
}

extension UpgradeSafetyDeferralCoordinator {
    static func carryoverState(
        existingRecord: UpgradeSafetyRequirementRecord?,
        entry: EffectivePolicyEnvelopeV2UpgradeSafetyPackage,
        semanticDigest: String
    ) -> UpgradeSafetyCarryover {
        let sameRequirement = existingRecord?.upgradeRequirementID == entry.upgradeRequirementId
        let carriedCount = sameRequirement ? (existingRecord?.deferralCount ?? 0) : 0
        let carriedDisposition: UpgradeSafetyDeadlineDispositionV1
        if entry.deadlineAt == nil || !sameRequirement {
            carriedDisposition = .notReached
        } else {
            carriedDisposition = existingRecord?.deadlineDisposition ?? .notReached
        }
        let carriedGraceStart: UInt64?
        if sameRequirement,
           existingRecord?.semanticDigest == semanticDigest,
           entry.blockingBehavior == .notify_then_proceed
        {
            carriedGraceStart = existingRecord?.notificationGraceStartedAt
        } else {
            carriedGraceStart = nil
        }
        return UpgradeSafetyCarryover(
            sameRequirement: sameRequirement,
            deferralCount: carriedCount,
            deadlineDisposition: carriedDisposition,
            notificationGraceStartedAt: carriedGraceStart
        )
    }

    static func staleChainClosureReason(
        existingRecord: UpgradeSafetyRequirementRecord?,
        entry: EffectivePolicyEnvelopeV2UpgradeSafetyPackage,
        semanticDigest: String
    ) -> HomebrewUpgradeSafetyClosureReason {
        if existingRecord?.upgradeRequirementID != entry.upgradeRequirementId {
            return .cancelledRequirementRemoved
        }
        if existingRecord?.semanticDigest != semanticDigest {
            return .supersededPolicyChanged
        }
        return .supersededOperationInvalidated
    }

    static func closureReason(
        for target: HomebrewPackageReferenceV1,
        record: UpgradeSafetyRequirementRecord,
        currentPolicy: PolicyEnforcementContext?,
        fallbackReason: HomebrewUpgradeSafetyClosureReason
    ) -> HomebrewUpgradeSafetyClosureReason {
        guard let currentPolicy else { return fallbackReason }
        if let (entry, quietHours) = matchingPackage(
            target: target,
            in: currentPolicy.upgradeSafety
        ), entry.upgradeRequirementId == record.upgradeRequirementID {
            let newDigest = semanticDigest(entry: entry, quietHours: quietHours)
            return newDigest == record.semanticDigest
                ? .supersededOperationInvalidated
                : .supersededPolicyChanged
        }
        return .cancelledRequirementRemoved
    }

    static func maxDeadlineDisposition(
        _ lhs: UpgradeSafetyDeadlineDispositionV1,
        _ rhs: UpgradeSafetyDeadlineDispositionV1
    ) -> UpgradeSafetyDeadlineDispositionV1 {
        func rank(_ value: UpgradeSafetyDeadlineDispositionV1) -> Int {
            switch value {
            case .notReached: 0
            case .blockedDetectionUnavailable: 1
            case .forced: 2
            }
        }
        return rank(rhs) > rank(lhs) ? rhs : lhs
    }

    static func requirementKey(for target: HomebrewPackageReferenceV1) -> String {
        "\(target.kind.rawValue):\(target.identity)"
    }

    static func matchesOperation(
        _ binding: UpgradeSafetyOfferBinding,
        operation: HomebrewContainmentRemoteOperation
    ) -> Bool {
        binding.operationID == operation.operationID.uuidString.lowercased()
            && binding.deliveryAttemptID == operation.deliveryAttemptID.uuidString.lowercased()
            && binding.offerDigest
                == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    operation.canonicalOfferDigest
                )
    }

    static func makeBinding(
        operation: HomebrewContainmentRemoteOperation,
        policy: PolicyEnforcementContext,
        entry: EffectivePolicyEnvelopeV2UpgradeSafetyPackage
    ) -> UpgradeSafetyOfferBinding {
        let packageKind = UpgradeSafetyPackageKindV1(rawValue: operation.target.kind.rawValue)
            ?? .formula
        return UpgradeSafetyOfferBinding(
            instanceID: policy.instanceId,
            deviceID: policy.deviceId,
            operationID: operation.operationID.uuidString.lowercased(),
            deliveryAttemptID: operation.deliveryAttemptID.uuidString.lowercased(),
            offerDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                operation.canonicalOfferDigest
            ),
            policyIdentity: UpgradeSafetyPolicyIdentityV1(
                effectiveRevision: operation.policyIdentity.effectiveRevision,
                authenticatedEnvelopeDigest: operation.policyIdentity.authenticatedEnvelopeDigest
            ),
            package: UpgradeSafetyPackageReferenceV1(
                kind: packageKind,
                identity: operation.target.identity
            ),
            targetVersion: entry.targetVersion,
            upgradeRequirementID: entry.upgradeRequirementId,
            deadlineAt: entry.deadlineAt
        )
    }

    static func matchingPackage(
        target: HomebrewPackageReferenceV1,
        in upgradeSafety: EffectivePolicyEnvelopeV2UpgradeSafety?
    ) -> (
        EffectivePolicyEnvelopeV2UpgradeSafetyPackage,
        EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours
    )? {
        guard let kind = UpgradeSafetyPackageKindV1(rawValue: target.kind.rawValue) else {
            return nil
        }
        return matchingPackage(kind: kind, identity: target.identity, in: upgradeSafety)
    }

    static func matchingPackage(
        kind: UpgradeSafetyPackageKindV1,
        identity: String,
        in upgradeSafety: EffectivePolicyEnvelopeV2UpgradeSafety?
    ) -> (
        EffectivePolicyEnvelopeV2UpgradeSafetyPackage,
        EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours
    )? {
        guard let upgradeSafety,
              let entry = upgradeSafety.packages.first(where: {
                $0.package.kind.rawValue == kind.rawValue && $0.package.identity == identity
              })
        else { return nil }
        return (entry, upgradeSafety.quietHours)
    }

    static func semanticDigest(
        entry: EffectivePolicyEnvelopeV2UpgradeSafetyPackage,
        quietHours: EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours
    ) -> String {
        let null = NSNull()
        let object: [String: Any] = [
            "package": [
                "kind": entry.package.kind.rawValue,
                "identity": entry.package.identity,
            ],
            "targetVersion": entry.targetVersion,
            "upgradeRequirementId": entry.upgradeRequirementId,
            "deadlineAt": entry.deadlineAt ?? null,
            "blockingBehavior": entry.blockingBehavior.rawValue,
            "blockingProcesses": entry.blockingProcesses.map {
                ["kind": $0.kind, "value": $0.value]
            },
            "quietHours": [
                "startMinute": quietHours.startMinute,
                "endMinute": quietHours.endMinute,
                "timeZone": quietHours.timeZone,
            ],
        ]
        let bytes = (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data()
        return DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: bytes))
        )
    }
}
