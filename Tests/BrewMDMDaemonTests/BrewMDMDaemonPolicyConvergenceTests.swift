import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon startup policy convergence")
struct BrewMDMDaemonPolicyConvergenceTests {
    @Test("a different-control-plane trust state reaches a recorded terminal reason")
    func differentControlPlaneTrustStateTerminates() async throws {
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let attempts = AttemptRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: statusStore,
            sleep: { _ in Issue.record("terminal trust refusal must not retry") }
        )

        let outcome = await convergence.run {
            await attempts.record()
            return .terminalFailure
        }

        #expect(outcome == .notConverging)
        #expect(await attempts.count == 1)
        #expect(statusStore.daemonStatus().state == .enrolledNotConverging)
        #expect(statusStore.daemonStatus().blockingReason == .policyTrustUnavailable)
    }

    @Test("retryable policy refresh backs off and stops at the generated attempt cap")
    func retryableRefreshIsBounded() async throws {
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let attempts = AttemptRecorder()
        let sleeps = SleepRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: statusStore,
            sleep: { await sleeps.record($0) }
        )

        let outcome = await convergence.run {
            await attempts.record()
            return .retryableFailure
        }

        #expect(outcome == .notConverging)
        #expect(await attempts.count == Int(DaemonRuntimeLimitsV1.policyRefreshMaximumAttempts))
        #expect(await sleeps.values == [
            UInt64(DaemonRuntimeLimitsV1.policyRefreshRetryBaseSeconds),
            UInt64(DaemonRuntimeLimitsV1.policyRefreshRetryMaximumSeconds),
        ])
        #expect(statusStore.daemonStatus().blockingReason == .policyTrustUnavailable)
    }
}

private actor AttemptRecorder {
    private(set) var count = 0

    func record() { count += 1 }
}

private actor SleepRecorder {
    private(set) var values: [UInt64] = []

    func record(_ seconds: UInt64) { values.append(seconds) }
}
