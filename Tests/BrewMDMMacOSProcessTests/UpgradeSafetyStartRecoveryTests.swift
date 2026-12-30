import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

extension UpgradeSafetyIntegrationTests {
    @Test("an expired upgrade records its recovery decision before the worker polls again")
    func expiredUpgradeRecordsRecoveryDecision() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer, deadlineAt: startTime + 86_400,
            initialNow: startTime, initialRunning: [], leaseDuration: 120
        )
        defer { harness.cleanup() }

        await harness.operationServer.setStartResponseLost(true)
        let retry = HomebrewRemoteOperationWorkerCycleOutcome.recoveryRetry(
            afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds
        )
        #expect(await harness.worker.runCycle() == retry)
        let pending = try #require(try harness.journal.read())
        let startRequest = try #require(pending.startRequest)
        #expect(pending.startReceipt == nil)
        let firstAttemptCount = await harness.operationServer.startCount
        try #require(firstAttemptCount > 0)

        let binding = harness.remoteOperation.targetBinding
        await harness.targetBindingProvider.setBinding(.init(
            endpointID: binding.endpointID,
            deviceKeyID: binding.deviceKeyID,
            deviceKeyFingerprint: binding.deviceKeyFingerprint,
            authorityVersion: binding.authorityVersion + 1
        ))
        harness.clock.set(startTime + 120)
        #expect(await harness.worker.runCycle() == retry)
        let terminal = try #require(try harness.journal.read())
        let record = try decodeOperationJournalRecordV1(terminal.record)
        try #require(record.phase == "terminal", "Expected a terminal decision after recovery")
        #expect(record.failureReason == "target-authority-changed")
        #expect(terminal.startRequest == startRequest)
        #expect(terminal.startReceipt == nil)
        #expect(await harness.operationServer.pollCount == 1)

        #expect(await harness.worker.runCycle() == .immediateRepoll)
        #expect(await harness.operationServer.pollCount == 2)
        #expect(await harness.operationServer.startCount == firstAttemptCount)
        #expect(await harness.operationServer.failureCount == 0)
        #expect(await harness.executor.executionCount == 0)
    }

    @Test("an expired upgrade recovers its lost start receipt before polling another offer", arguments: [false, true])
    func expiredUpgradeRecoversPersistedStart(bindingTemporarilyUnavailable: Bool) async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: startTime + 86_400,
            initialNow: startTime,
            initialRunning: [],
            leaseDuration: 120
        )
        defer { harness.cleanup() }

        // The server accepts the start, but the daemon never sees the receipt.
        await harness.operationServer.setStartResponseLost(true)
        let retry = HomebrewRemoteOperationWorkerCycleOutcome.recoveryRetry(
            afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds
        )
        #expect(await harness.worker.runCycle() == retry)
        let pending = try #require(try harness.journal.read())
        let startRequest = try #require(pending.startRequest)
        #expect(pending.startReceipt == nil)
        #expect(try decodeOperationJournalRecordV1(pending.record).phase == "preflight-accepted")
        #expect(await harness.executor.executionCount == 0)
        let firstAttemptCount = await harness.operationServer.startCount

        harness.clock.set(startTime + 120)
        harness.detector.setRunning(["com.example.FixtureEditor"])
        if bindingTemporarilyUnavailable {
            await harness.targetBindingProvider.setBinding(nil)
            #expect(await harness.worker.runCycle() == retry)
            #expect(try harness.journal.read()?.record == pending.record)
            #expect(try harness.journal.read()?.startRequest == startRequest)
            #expect(await harness.operationServer.startCount == firstAttemptCount)
            #expect(await harness.operationServer.pollCount == 1)
            await harness.targetBindingProvider.setBinding(harness.remoteOperation.targetBinding)
        }
        #expect(await harness.worker.runCycle() == retry)
        #expect(try harness.journal.read()?.record == pending.record)
        #expect(try harness.journal.read()?.startRequest == startRequest)
        #expect(await harness.operationServer.startCount > firstAttemptCount)
        #expect(await harness.statusServer.statuses().map(\.state) == [.evaluating, .ready])

        await harness.operationServer.setStartResponseLost(false)
        #expect(await harness.worker.runCycle() == .immediateRepoll)
        let terminal = try #require(try harness.journal.read())
        #expect(terminal.startRequest == startRequest)
        let receipt = try decodeOperationStartReceiptV1(try #require(terminal.startReceipt))
        #expect(receipt.acceptedAt == startTime)
        #expect(terminal.acknowledgementReceipt == pending.acknowledgementReceipt)
        #expect(terminal.recoveryContext == pending.recoveryContext)
        let report = try decodeHomebrewContainmentReportV1(try #require(terminal.report))
        #expect(report.executionId == receipt.operationId)
        #expect(report.outcome == .containmentUnknown)
        let resultReceipt = try decodeOperationResultReceiptV1(try #require(terminal.resultReceipt))
        #expect(resultReceipt.operationId == receipt.operationId)
        #expect(resultReceipt.targetState == "failed")
        #expect(await harness.executor.executionCount == 0)
        let attempts = await harness.operationServer.startAttempts
        #expect(attempts.last == startRequest)
        #expect(attempts.allSatisfy { $0 == startRequest })

        let replacement = try harness.makeOffer(
            operationID: "40000000-0000-4000-8000-000000000099",
            deliveryAttemptID: "50000000-0000-4000-8000-000000000099",
            offeredAt: startTime + 120,
            leaseExpiresAt: startTime + 240
        )
        await harness.operationServer.enqueueOffer(replacement)
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        let statuses = await harness.statusServer.statuses()
        #expect(statuses.last?.operationId == replacement.operationId)
        #expect(statuses.last?.state == .deferredBlockingProcess)
        #expect(await harness.executor.executionCount == 0)
    }
}
