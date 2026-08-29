import BrewMDMProtocol
import Foundation

package enum UpgradeSafetyDeferralError: Error, Equatable, Sendable {
    case invalidPolicy
    case detectionUnavailable
}

package protocol UpgradeSafetyBlockingProcessDetecting: Sendable {
    /// Returns the configured identifiers which are presently running. A detector
    /// must throw rather than return an empty result when it cannot establish a
    /// complete answer for every requested identifier.
    func runningBundleIdentifiers(
        _ identifiers: [String]
    ) throws -> [String]
}

package enum UpgradeSafetyDeferralDisposition: Equatable, Sendable {
    case ready(blockingProcesses: [String])
    case deferred(blockingProcesses: [String], nextEvaluationAt: UInt64)
    case deferredQuietHours(blockingProcesses: [String], nextEvaluationAt: UInt64)
    case notificationGrace(blockingProcesses: [String], nextEvaluationAt: UInt64)
    case deadlineForced(blockingProcesses: [String])
    case detectionUnavailable(nextEvaluationAt: UInt64, deadlineBlocked: Bool)
}

package struct UpgradeSafetyDeferralEvaluator: Sendable {
    package let retrySeconds: UInt64

    package init(retrySeconds: UInt64) {
        precondition(retrySeconds > 0)
        self.retrySeconds = retrySeconds
    }

    // Keep time, policy, target, and detector authority explicit at this boundary.
    // swiftlint:disable:next function_parameter_count
    package func evaluate(
        policy: EffectivePolicyEnvelopeV2UpgradeSafetyPackage,
        quietHours: EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours,
        target: HomebrewPackageReferenceV1,
        now: UInt64,
        localMinuteOfDay: UInt64?,
        notificationGraceStartedAt: UInt64? = nil,
        detector: any UpgradeSafetyBlockingProcessDetecting
    ) throws -> UpgradeSafetyDeferralDisposition {
        guard policy.package.kind.rawValue == target.kind.rawValue,
              policy.package.identity == target.identity
        else { throw UpgradeSafetyDeferralError.invalidPolicy }

        let deadlineReached = policy.deadlineAt.map { now >= $0 } ?? false
        let configured = policy.blockingProcesses.map(\.value)
        let running: [String]
        if configured.isEmpty {
            running = []
        } else {
            do {
                running = try detector.runningBundleIdentifiers(configured)
            } catch {
                let next = now.addingReportingOverflow(retrySeconds)
                return .detectionUnavailable(
                    nextEvaluationAt: next.overflow ? UInt64.max : next.partialValue,
                    deadlineBlocked: deadlineReached
                )
            }
        }

        let expected = Set(configured)
        guard running == running.sorted(),
              Set(running).count == running.count,
              Set(running).isSubset(of: expected)
        else {
            let next = now.addingReportingOverflow(retrySeconds)
            return .detectionUnavailable(
                nextEvaluationAt: next.overflow ? UInt64.max : next.partialValue,
                deadlineBlocked: deadlineReached
            )
        }
        if deadlineReached { return .deadlineForced(blockingProcesses: running) }
        let next = now.addingReportingOverflow(retrySeconds)
        let nextEvaluationAt = next.overflow ? UInt64.max : next.partialValue
        if UpgradeSafetyQuietHours.contains(
            minuteOfDay: localMinuteOfDay, quietHours: quietHours
        ) {
            return .deferredQuietHours(
                blockingProcesses: running,
                nextEvaluationAt: nextEvaluationAt
            )
        }
        guard !running.isEmpty else { return .ready(blockingProcesses: []) }
        switch policy.blockingBehavior {
        case .defer:
            return .deferred(
                blockingProcesses: running,
                nextEvaluationAt: nextEvaluationAt
            )
        case .notify_then_proceed:
            let graceStart = notificationGraceStartedAt ?? now
            let grace = graceStart.addingReportingOverflow(
                UpgradeSafetyPolicyLimitsV2.notifyThenProceedGraceSeconds
            )
            guard now < (grace.overflow ? UInt64.max : grace.partialValue) else {
                return .ready(blockingProcesses: running)
            }
            return .notificationGrace(
                blockingProcesses: running,
                nextEvaluationAt: grace.overflow ? UInt64.max : grace.partialValue
            )
        case .proceed:
            return .ready(blockingProcesses: running)
        }
    }
}

package enum UpgradeSafetyQuietHours {
    /// Missing local civil time fails closed until a deadline is reached after a
    /// complete detector pass. Equal endpoints intentionally mean all day.
    package static func contains(
        minuteOfDay: UInt64?,
        quietHours: EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours
    ) -> Bool {
        guard let minuteOfDay,
              minuteOfDay <= UpgradeSafetyPolicyLimitsV2.upgradeSafetyMinuteOfDayMaximum
        else { return true }
        let start = quietHours.startMinute
        let end = quietHours.endMinute
        if start == end { return true }
        if start < end { return minuteOfDay >= start && minuteOfDay < end }
        return minuteOfDay >= start || minuteOfDay < end
    }
}
