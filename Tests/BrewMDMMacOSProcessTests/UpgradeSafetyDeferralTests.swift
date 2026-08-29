import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("Upgrade safety deferral")
struct UpgradeSafetyDeferralTests {
    @Test("running blocker defers at the policy retry cadence")
    func runningBlockerDefers() throws {
        let evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: 300)

        let result = try evaluator.evaluate(
            policy: policy(behavior: .defer, deadlineAt: nil),
            quietHours: quietHours(),
            target: target,
            now: 1_000,
            localMinuteOfDay: 600,
            detector: Detector(result: ["com.example.Editor"])
        )

        #expect(result == .deferred(
            blockingProcesses: ["com.example.Editor"], nextEvaluationAt: 1_300
        ))
    }

    @Test("detector failure fails closed and schedules a retry")
    func detectorFailureFailsClosed() throws {
        let evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: 300)

        let result = try evaluator.evaluate(
            policy: policy(behavior: .defer, deadlineAt: 2_000),
            quietHours: quietHours(),
            target: target,
            now: 1_000,
            localMinuteOfDay: 600,
            detector: Detector(fails: true)
        )

        #expect(result == .detectionUnavailable(
            nextEvaluationAt: 1_300, deadlineBlocked: false
        ))
    }

    @Test("an empty blocker configuration does not invoke the detector")
    func emptyBlockerConfigurationSkipsDetection() throws {
        let evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: 300)

        let result = try evaluator.evaluate(
            policy: policy(
                behavior: .defer,
                deadlineAt: nil,
                blockingProcesses: []
            ),
            quietHours: quietHours(),
            target: target,
            now: 1_000,
            localMinuteOfDay: 600,
            detector: Detector(fails: true)
        )

        #expect(result == .ready(blockingProcesses: []))
    }

    @Test("detector output outside the configured set fails closed")
    func malformedDetectorOutputFailsClosed() throws {
        let evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: 300)

        let result = try evaluator.evaluate(
            policy: policy(behavior: .defer, deadlineAt: nil),
            quietHours: quietHours(),
            target: target,
            now: 1_000,
            localMinuteOfDay: 600,
            detector: Detector(result: ["com.example.Unrelated"])
        )

        #expect(result == .detectionUnavailable(
            nextEvaluationAt: 1_300, deadlineBlocked: false
        ))
    }

    @Test("deadline forces the next opportunity when a blocker remains")
    func deadlineForcesNextOpportunity() throws {
        let evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: 300)

        let result = try evaluator.evaluate(
            policy: policy(behavior: .defer, deadlineAt: 1_000),
            quietHours: quietHours(),
            target: target,
            now: 1_000,
            localMinuteOfDay: 600,
            detector: Detector(result: ["com.example.Editor"])
        )

        #expect(result == .deadlineForced(blockingProcesses: ["com.example.Editor"]))
    }

    @Test("quiet hours defer after a complete detector pass")
    func quietHoursDeferAfterDetection() throws {
        let evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: 300)

        let result = try evaluator.evaluate(
            policy: policy(behavior: .proceed, deadlineAt: nil),
            quietHours: quietHours(start: 600, end: 720),
            target: target,
            now: 1_000,
            localMinuteOfDay: 600,
            detector: Detector(result: [])
        )

        #expect(result == .deferredQuietHours(
            blockingProcesses: [], nextEvaluationAt: 1_300
        ))
    }

    @Test("detector unavailability remains fail closed after the deadline")
    func deadlineDoesNotOverrideDetectorFailure() throws {
        let evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: 300)

        let result = try evaluator.evaluate(
            policy: policy(behavior: .defer, deadlineAt: 1_000),
            quietHours: quietHours(),
            target: target,
            now: 1_000,
            localMinuteOfDay: 600,
            detector: Detector(fails: true)
        )

        #expect(result == .detectionUnavailable(
            nextEvaluationAt: 1_300, deadlineBlocked: true
        ))
    }

    @Test("notification grace is durable and does not restart on a retry")
    func notificationGraceDoesNotRestart() throws {
        let evaluator = UpgradeSafetyDeferralEvaluator(retrySeconds: 300)
        let candidate = policy(behavior: .notify_then_proceed, deadlineAt: nil)

        let first = try evaluator.evaluate(
            policy: candidate,
            quietHours: quietHours(),
            target: target,
            now: 1_000,
            localMinuteOfDay: 600,
            detector: Detector(result: ["com.example.Editor"])
        )
        let completed = try evaluator.evaluate(
            policy: candidate,
            quietHours: quietHours(),
            target: target,
            now: 1_900,
            localMinuteOfDay: 600,
            notificationGraceStartedAt: 1_000,
            detector: Detector(result: ["com.example.Editor"])
        )

        #expect(first == .notificationGrace(
            blockingProcesses: ["com.example.Editor"], nextEvaluationAt: 1_900
        ))
        #expect(completed == .ready(blockingProcesses: ["com.example.Editor"]))
    }

    private let target = HomebrewPackageReferenceV1(
        kind: .cask, identity: "example/editor"
    )

    private func policy(
        behavior: EffectivePolicyEnvelopeV2UpgradeSafetyPackageBlockingBehavior,
        deadlineAt: UInt64?,
        blockingProcesses: [String] = ["com.example.Editor"]
    ) -> EffectivePolicyEnvelopeV2UpgradeSafetyPackage {
        .init(
            package: .init(kind: .cask, identity: "example/editor"),
            targetVersion: "2.0.0",
            upgradeRequirementId: "10000000-0000-4000-8000-000000000001",
            deadlineAt: deadlineAt,
            blockingBehavior: behavior,
            blockingProcesses: blockingProcesses.map { .init(value: $0) }
        )
    }

    private func quietHours(
        start: UInt64 = 60, end: UInt64 = 120
    ) -> EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours {
        .init(startMinute: start, endMinute: end, timeZone: "Europe/London")
    }
}

private struct Detector: UpgradeSafetyBlockingProcessDetecting {
    let result: [String]
    let fails: Bool

    init(result: [String] = [], fails: Bool = false) {
        self.result = result
        self.fails = fails
    }

    func runningBundleIdentifiers(_: [String]) throws -> [String] {
        if fails { throw UpgradeSafetyDeferralError.detectionUnavailable }
        return result
    }
}
