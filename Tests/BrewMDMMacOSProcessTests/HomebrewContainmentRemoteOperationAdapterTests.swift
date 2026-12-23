import BrewMDMPolicy
import BrewMDMProtocol
import Darwin
import Foundation
import Testing
import os

@testable import BrewMDMMacOSProcess

@Suite("remote containment adapter")
struct HomebrewContainmentRemoteOperationAdapterTests {
    @Test("the cross-process lease encloses refresh, revalidation, and execution")
    func leaseEnclosesRemoteAuthorityBoundary() async throws {
        let events = RemoteEventLog()
        let binding = remoteBinding()
        let identity = HomebrewContainmentRemotePolicyIdentity(
            effectiveRevision: 7,
            authenticatedEnvelopeDigest: digestText(0x11)
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000201")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: HomebrewPackageReferenceV1(
                kind: .formula,
                identity: "homebrew/core/git"
            ),
            targetBinding: binding,
            policyIdentity: identity
        )
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: binding
            ),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: identity
            ),
            runner: RemoteRunner(events: events),
            committer: RemoteCommitter(events: events)
        )

        let disposition = try await adapter.run(operation)

        #expect(disposition == .executed(HomebrewContainmentExecutionResult(
            outcome: .executedContained,
            report: nil
        )))
        #expect(events.values == [
            "gate-acquire", "journal", "latch", "binding", "refresh", "policy", "binding",
            "execute", "binding", "start", "binding", "journal", "binding", "launch",
            "gate-release",
        ])
    }

    @Test("an exact journal witness permits output, report and result replay in order",
          arguments: [true, false])
    func matchingPendingReportIsDecidedBeforeFlush(named: Bool) async throws {
        let fixture = try RemoteJournalFixture()
        let operation = try fixture.persistOffer()
        let pending = try await fixture.commitInterruptedExecution(operation)
        try fixture.latch.retain(pending, origin: .remote(operationID: named ? operation.operationID : nil))

        let adapter = fixture.adapter(for: operation, expecting: pending)
        #expect(try await adapter.run(operation) == .terminalReplay)
        #expect(fixture.events.values == ["gate-acquire", "output", "report", "result", "gate-release"])
        let saved = try #require(try fixture.journal.read())
        #expect(saved.outputChunkReceipt != nil)
        #expect(saved.resultReceipt != nil)
        #expect(try fixture.latch.pendingRecord() == nil)
    }

    @Test("a local or scheduled record is delivered without a journal witness")
    func localRecordIsDeliveredWithoutJournalWitness() async throws {
        let fixture = try RemoteJournalFixture()
        let operation = try fixture.persistOffer()
        let pending = try remoteReport(executionID: remoteUnrelatedExecutionID)
        try fixture.latch.retain(pending, origin: .localOrScheduled)
        let before = try fixture.journal.read()

        let adapter = fixture.adapter(for: operation, expecting: pending)
        #expect(try await adapter.run(operation) == .recoveredPendingReport)
        #expect(fixture.events.values == ["gate-acquire", "report", "gate-release"])
        #expect(try fixture.latch.pendingRecord() == nil)
        #expect(try fixture.journal.read()?.record == before?.record)
    }

    @Test("a named remote latch must agree with the exact report's journal witness")
    func retainedRemoteOriginMustMatchJournalWitness() async throws {
        let fixture = try RemoteJournalFixture()
        let operation = try fixture.persistOffer()
        let pending = try await fixture.commitInterruptedExecution(operation)
        let wrongOrigin = HomebrewContainmentReportOrigin.remote(operationID: remoteUnrelatedExecutionID)
        try fixture.latch.retain(pending, origin: wrongOrigin)
        let before = try fixture.journal.read()

        let adapter = fixture.adapter(for: operation, expecting: pending)
        #expect(try await adapter.run(operation) == .reportRecoveryUnavailableOrCorrupt)
        #expect(fixture.events.values == ["gate-acquire", "gate-release"])
        #expect(try fixture.latch.pendingRecord() == .init(report: pending, origin: wrongOrigin))
        #expect(try fixture.journal.read()?.record == before?.record)
    }

    @Test("a journal for the next offer cannot witness a prior retained remote report",
          arguments: [true, false])
    func priorOperationReportIsNotWitnessedByCurrentOffer(named: Bool) async throws {
        let fixture = try RemoteJournalFixture()
        let operation = try fixture.persistOffer()
        _ = try await fixture.commitInterruptedExecution(operation)
        let pending = try remoteReport(executionID: remoteUnrelatedExecutionID)
        let origin = HomebrewContainmentReportOrigin.remote(operationID: named ? remoteUnrelatedExecutionID : nil)
        try fixture.latch.retain(pending, origin: origin)
        let before = try fixture.journal.read()

        let adapter = fixture.adapter(for: operation, expecting: pending)
        #expect(try await adapter.run(operation) == .reportRecoveryUnavailableOrCorrupt)
        #expect(fixture.events.values == ["gate-acquire", "gate-release"])
        #expect(try fixture.latch.pendingRecord() == .init(report: pending, origin: origin))
        #expect(try fixture.journal.read()?.record == before?.record)
    }

    @Test(arguments: RemoteJournalMismatch.allCases)
    func anyJournalCoordinateMismatchFailsClosed(
        _ mismatch: RemoteJournalMismatch
    ) async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: operation.targetBinding
            ),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: PendingRemoteRunner(events: events),
            committer: MismatchedJournalCommitter(events: events, mismatch: mismatch)
        )

        #expect(
            try await adapter.run(operation) == .journalAuthorityUnavailableOrCorrupt
        )
        #expect(events.values == ["gate-acquire", "journal", "gate-release"])
    }

    @Test("unavailable target authority is durably failed before preflight")
    func unavailableTargetAuthorityPersistsPrelaunchFailure() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let committer = RecordingPrelaunchCommitter(events: events)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: UnavailableRemoteBindingProvider(events: events),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: PendingRemoteRunner(events: events),
            committer: committer
        )

        #expect(try await adapter.run(operation) == .targetAuthorityChanged)
        #expect(await committer.failures == [
            HomebrewContainmentRemotePrelaunchFailure.targetAuthorityChanged,
        ])
        #expect(events.values == [
            "gate-acquire", "journal", "latch", "binding-unavailable",
            "prelaunch-failure", "gate-release",
        ])
    }

    @Test("failed fresh policy refresh is durably failed before start")
    func unavailablePolicyRefreshPersistsPrelaunchFailure() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let committer = RecordingPrelaunchCommitter(events: events)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: operation.targetBinding
            ),
            policyRefresher: UnavailableRemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: PendingRemoteRunner(events: events),
            committer: committer
        )

        #expect(try await adapter.run(operation) == .policyChanged)
        #expect(await committer.failures == [.policyRefreshUnavailable])
    }

    @Test("unavailable fresh policy identity is durably failed before start")
    func unavailablePolicyIdentityPersistsPrelaunchFailure() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let committer = RecordingPrelaunchCommitter(events: events)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: operation.targetBinding
            ),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: UnavailableRemotePolicyIdentityProvider(events: events),
            runner: PendingRemoteRunner(events: events),
            committer: committer
        )

        #expect(try await adapter.run(operation) == .policyChanged)
        #expect(await committer.failures == [.policyChanged])
    }

    @Test("target authority is revalidated after post-start work immediately before launch")
    func postStartTargetAuthorityLossPersistsTerminalFailure() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let changed = HomebrewContainmentRemoteTargetBinding(
            endpointID: operation.targetBinding.endpointID,
            deviceKeyID: operation.targetBinding.deviceKeyID,
            deviceKeyFingerprint: operation.targetBinding.deviceKeyFingerprint,
            authorityVersion: operation.targetBinding.authorityVersion + 1
        )
        let bindings = SequencedRemoteBindingProvider(
            events: events,
            bindings: [
                operation.targetBinding, operation.targetBinding,
                operation.targetBinding, operation.targetBinding, changed,
            ]
        )
        let committer = RecordingPrelaunchCommitter(events: events)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: bindings,
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: RemoteRunner(events: events),
            committer: committer
        )

        await #expect(throws: HomebrewContainmentRemoteOperationError.targetAuthorityChanged) {
            try await adapter.run(operation)
        }
        #expect(await committer.startCount == 1)
        #expect(await committer.terminalFailures == [.targetAuthorityChanged])
        #expect(!events.values.contains("launch"))
    }

    @Test("target authority loss before the output-capture marker leaves report journalling to the coordinator")
    func captureMarkerAuthorityLossDoesNotBypassReservedReport() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let changed = HomebrewContainmentRemoteTargetBinding(
            endpointID: operation.targetBinding.endpointID,
            deviceKeyID: operation.targetBinding.deviceKeyID,
            deviceKeyFingerprint: operation.targetBinding.deviceKeyFingerprint,
            authorityVersion: operation.targetBinding.authorityVersion + 1
        )
        let bindings = SequencedRemoteBindingProvider(
            events: events,
            bindings: [
                operation.targetBinding, operation.targetBinding, operation.targetBinding,
                operation.targetBinding, changed,
            ]
        )
        let committer = RecordingPrelaunchCommitter(events: events)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: bindings,
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: CapturingRemoteRunner(events: events),
            committer: committer
        )

        await #expect(throws: HomebrewContainmentRemoteOperationError.targetAuthorityChanged) {
            try await adapter.run(operation)
        }
        #expect(await committer.startCount == 1)
        #expect(await committer.terminalFailures.isEmpty)
        #expect(!events.values.contains("launch"))
    }

    @Test("terminal journal replay never starts or launches again")
    func terminalJournalReplayNeverLaunches() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: operation.targetBinding
            ),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: PendingRemoteRunner(events: events),
            committer: RemoteCommitter(events: events, phase: .terminal)
        )

        #expect(try await adapter.run(operation) == .terminalReplay)
        #expect(events.values == [
            "gate-acquire", "journal", "latch", "gate-release",
        ])
    }

    @Test("preflight-accepted resumes exact start delivery and execution")
    func preflightAcceptedResumesStartAndExecution() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: operation.targetBinding
            ),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: RemoteRunner(events: events),
            committer: RemoteCommitter(events: events, phase: .preflightAccepted)
        )

        guard case .executed = try await adapter.run(operation) else {
            Issue.record("resumable journal phase did not execute")
            return
        }
        #expect(events.values.contains("start"))
        #expect(events.values.contains("launch"))
    }

    @Test("restart from accepted start never relaunches an operation")
    func acceptedStartRestartDoesNotRelaunch() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let committer = RepeatRunCommitter(
            events: events,
            operation: operation,
            phase: .startAccepted
        )
        let runner = TerminalDecidingRemoteRunner(events: events)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: EmptyRemoteLatch(events: events),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: operation.targetBinding
            ),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: runner,
            committer: committer
        )

        #expect(
            try await adapter.run(operation) == .journalAuthorityUnavailableOrCorrupt
        )
        #expect(await runner.launchCount == 0)
        #expect(await committer.terminalDecisionCount == 0)
    }

    @Test("unproven pending report authority prevents delivery and clearance")
    func unprovenPendingReportNeverFlushes() async throws {
        let fixture = try RemoteJournalFixture()
        let operation = try fixture.persistOffer()
        let pending = try remoteReport(executionID: operation.operationID)
        let origin = HomebrewContainmentReportOrigin.remote(operationID: operation.operationID)
        try fixture.latch.retain(pending, origin: origin)

        let adapter = fixture.adapter(for: operation, expecting: pending)
        #expect(try await adapter.run(operation) == .reportRecoveryUnavailableOrCorrupt)
        #expect(fixture.events.values == ["gate-acquire", "gate-release"])
        #expect(try fixture.latch.pendingRecord() == .init(report: pending, origin: origin))
    }

    @Test("retained remote report after accepted start still needs a terminal witness",
          arguments: [false, true])
    func acceptedStartCrashRequiresTerminalWitness(witnessDisappears: Bool) async throws {
        let fixture = try RemoteJournalFixture()
        let operation = try fixture.persistOffer()
        let pending = try await fixture.acceptStartAndMakeReport(operation)
        let origin = HomebrewContainmentReportOrigin.remote(operationID: operation.operationID)
        try fixture.latch.retain(pending, origin: origin)
        try #require(try fixture.latch.pendingRecord() == .init(report: pending, origin: origin))
        let before = try #require(try fixture.journal.read())
        try #require(try decodeOperationJournalRecordV1(before.record).phase == "start-accepted")
        try #require(before.report == nil)

        let absentWitness = witnessDisappears ? try RemoteJournalFixture() : nil
        let adapter = fixture.adapter(for: operation, expecting: pending, absentWitness: absentWitness)
        #expect(try await adapter.run(operation) == .reportRecoveryUnavailableOrCorrupt)
        #expect(fixture.events.values == (witnessDisappears
            ? ["gate-acquire", "witness-refused", "gate-release"]
            : ["gate-acquire", "gate-release"]))
        #expect(try fixture.latch.pendingRecord() == .init(report: pending, origin: origin))
        #expect(try fixture.journal.read()?.integrity == before.integrity)
        if let absentWitness {
            #expect(try absentWitness.journal.read() == nil)
        }
    }

    @Test("corrupt pending report latch fails closed before preflight")
    func corruptPendingReportLatchNeverExecutes() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: CorruptRemoteLatch(events: events),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: operation.targetBinding
            ),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operation.policyIdentity
            ),
            runner: PendingRemoteRunner(events: events),
            committer: RemoteCommitter(events: events)
        )

        #expect(
            try await adapter.run(operation) == .reportRecoveryUnavailableOrCorrupt
        )
        #expect(events.values == [
            "gate-acquire", "journal", "latch-corrupt", "gate-release",
        ])
    }

    @Test("a refused containment report lets read-only commands run and holds package work")
    func refusedContainmentReportStillRunsCommands() async throws {
        let fixture = try RemoteJournalFixture()
        let operation = try fixture.persistOffer()
        let pending = try await fixture.commitInterruptedExecution(operation)
        let origin = HomebrewContainmentReportOrigin.remote(operationID: operation.operationID)
        try fixture.latch.retain(pending, origin: origin)
        let server = RemoteWaitingServer(command: try remoteCommandOffer())
        let worker = HomebrewRemoteOperationWorker(
            client: server.client,
            committer: fixture.committer,
            runner: fixture.adapter(for: operation, expecting: pending, delivery: server.acceptReport),
            commandWorker: RemoteCommandRecorder(events: server.events),
            reportWaiting: server.recordWaiting
        )
        let retry = HomebrewRemoteOperationWorkerCycleOutcome.recoveryRetry(
            afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds
        )

        #expect(await worker.runCycle() == retry)
        #expect(await worker.runCycle() == retry)

        #expect(server.events.values == ["command-poll", "command", "command-poll", "command"])
        #expect(try fixture.latch.pendingRecord() == .init(report: pending, origin: origin))
        #expect(server.waiting == [true, true])

        server.accept()
        #expect(await worker.runCycle() == .immediateRepoll)

        #expect(server.events.values.suffix(2) == ["command-poll", "offer-poll"])
        #expect(try fixture.latch.pendingRecord() == nil)
        #expect(server.waiting == [true, true, false])
    }

    @Test(
        "a refused result keeps commands running, holds the latch, and is not sent again once settled",
        arguments: [3, 6])
    func refusedResultKeepsPolling(acceptedOnAttempt: Int) async throws {
        let clock = OSAllocatedUnfairLock(initialState: UInt64(100))
        let sent = OSAllocatedUnfairLock(initialState: 0)
        let fixture = try RemoteJournalFixture(
            answerResult: {
                let attempt = sent.withLock { value in
                    value += 1
                    return value
                }
                if attempt < acceptedOnAttempt { throw HomebrewRemoteOperationClientError.refused }
            },
            now: { clock.withLock { $0 } }
        )
        let operation = try fixture.persistOffer()
        let pending = try await fixture.commitInterruptedExecution(operation)
        try fixture.latch.retain(pending, origin: .remote(operationID: operation.operationID))
        let server = RemoteWaitingServer(command: try remoteCommandOffer())
        let worker = HomebrewRemoteOperationWorker(
            client: server.client,
            committer: fixture.committer,
            runner: fixture.adapter(for: operation, expecting: pending),
            commandWorker: RemoteCommandRecorder(events: server.events),
            reportWaiting: server.recordWaiting
        )
        // The result is settled by acceptance, or given up after the minimum refusals.
        let cycles = min(acceptedOnAttempt, HomebrewReportRefusals.minimumRefusals)

        for _ in 1 ..< cycles {
            #expect(await worker.runCycle() == .recoveryRetry(
                afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds
            ))
            #expect(try fixture.latch.pendingRecord() != nil)
            clock.withLock { $0 += HomebrewReportRefusals.minimumSeconds }
        }
        #expect(await worker.runCycle() == .operationProcessed)

        #expect(try fixture.latch.pendingRecord() == nil)
        #expect(server.events.values == (0 ..< cycles).flatMap { _ in ["command-poll", "command"] })
        #expect(server.waiting == Array(repeating: true, count: cycles - 1) + [false])

        server.accept()
        #expect(await worker.runCycle() == .immediateRepoll)

        #expect(server.events.values.suffix(2) == ["command-poll", "offer-poll"])
        #expect(sent.withLock { $0 } == cycles)
    }
}

private final class RemoteWaitingServer: Sendable {
    let events = RemoteEventLog()
    private let accepting = OSAllocatedUnfairLock(initialState: false)
    private let command: Data

    init(command: CommandOfferV1) {
        self.command = (try? JSONEncoder().encode(command)) ?? Data()
    }

    private let reported = OSAllocatedUnfairLock(initialState: [Bool]())

    var waiting: [Bool] { reported.withLock { $0 } }
    @Sendable func recordWaiting(_ value: Bool) { reported.withLock { $0.append(value) } }

    func accept() { accepting.withLock { $0 = true } }

    @Sendable func acceptReport() throws {
        guard accepting.withLock({ $0 }) else { throw RemoteTestError.unavailable }
    }

    var client: HomebrewRemoteOperationClient {
        HomebrewRemoteOperationClient(
            ports: HomebrewRemoteOperationHTTPPorts(
                receiveCommandOffer: { [events, accepting, command] in
                    events.append("command-poll")
                    return accepting.withLock { $0 } ? nil : command
                },
                receiveOffer: { [events] in
                    events.append("offer-poll")
                    return nil
                },
                acknowledge: { _ in Data() }, start: { _ in Data() },
                outputChunk: { _ in Data() }, result: { _ in Data() }
            ),
            now: { 100 },
            wait: { _ in }
        )
    }
}

private struct RemoteCommandRecorder: HomebrewRemoteCommandWorkerRunning {
    let events: RemoteEventLog
    func drain() async -> Bool { true }
    func run(_: CommandOfferV1) async -> Bool {
        events.append("command")
        return true
    }
}

private func remoteCommandOffer() throws -> CommandOfferV1 {
    try buildCommandOfferV1(CommandOfferDraftV1(
        operationId: "10000000-0000-4000-8000-000000000204",
        deliveryAttemptId: "20000000-0000-4000-8000-000000000204",
        requestDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x10, count: 32)),
        targetBinding: TargetBindingV1(
            endpointId: "30000000-0000-4000-8000-000000000203",
            deviceKeyId: "40000000-0000-4000-8000-000000000203",
            deviceKeyFingerprint: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                Data(repeating: 0x20, count: 32)
            ),
            authorityVersion: 1
        ),
        subcommand: "doctor", mutating: false, target: nil, flags: [],
        policyIdentity: PolicyIdentityV1(
            effectiveRevision: 7,
            authenticatedEnvelopeDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                Data(repeating: 0x30, count: 32)
            )
        ),
        offeredAt: 100, leaseExpiresAt: 101
    ))
}

private final class RemoteEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] { lock.withLock { storage } }
    func append(_ value: String) { lock.withLock { storage.append(value) } }
}

private struct RemoteGate: HomebrewContainmentInvocationGating {
    let events: RemoteEventLog

    func acquire() -> any HomebrewContainmentInvocationLease {
        events.append("gate-acquire")
        return RemoteLease(events: events)
    }
}

private final class RemoteLease: HomebrewContainmentInvocationLease, @unchecked Sendable {
    let events: RemoteEventLog
    init(events: RemoteEventLog) { self.events = events }
    func release() { events.append("gate-release") }
}

private struct EmptyRemoteLatch: HomebrewContainmentReportLatching {
    let events: RemoteEventLog
    func pendingReport() -> HomebrewContainmentReportV1? {
        events.append("latch")
        return nil
    }
    func retain(_ report: HomebrewContainmentReportV1) throws {}
    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {}
    func clear(_ report: HomebrewContainmentReportV1) throws {}
}

private final class RemoteJournalFixture {
    let directory: URL
    let journal: DarwinHomebrewRemoteOperationJournal
    let latch: DarwinHomebrewContainmentReportLatch
    let committer: HomebrewRemoteOperationJournalCommitter
    let events = RemoteEventLog()

    init(
        answerResult: @escaping @Sendable () throws -> Void = {},
        now: @escaping @Sendable () -> UInt64 = { 100 }
    ) throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-adapter-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, S_IRWXU) == 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw RemoteTestError.unavailable
        }
        journal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path)
        latch = DarwinHomebrewContainmentReportLatch(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        committer = HomebrewRemoteOperationJournalCommitter(
            journal: journal,
            client: HomebrewRemoteOperationClient(
                ports: HomebrewRemoteOperationHTTPPorts(
                    receiveOffer: { nil },
                    acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
                    start: { try JournalFixture.startReceipt(for: $0) },
                    outputChunk: { [events] bytes in
                        events.append("output")
                        return try JournalFixture.outputChunkReceipt(for: bytes)
                    },
                    result: { [events, latch] bytes in
                        events.append("result")
                        #expect(try latch.pendingReport() != nil)
                        try answerResult()
                        return try remoteResultReceipt(for: bytes)
                    }
                ),
                now: { 100 },
                wait: { _ in }
            ),
            now: now
        )
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func persistOffer() throws -> HomebrewContainmentRemoteOperation {
        try committer.persistReceivedOffer(buildOperationOfferV1(OperationOfferDraftV1(
            operationId: "10000000-0000-4000-8000-000000000203",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000203",
            requestDigest: digestText(0x10),
            targetBinding: TargetBindingV1(
                endpointId: "30000000-0000-4000-8000-000000000203",
                deviceKeyId: "40000000-0000-4000-8000-000000000203",
                deviceKeyFingerprint: digestText(0x20),
                authorityVersion: 1
            ),
            operation: .install,
            target: HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/git"),
            policyIdentity: PolicyIdentityV1(
                effectiveRevision: 7,
                authenticatedEnvelopeDigest: digestText(0x30)
            ),
            offeredAt: 100,
            leaseExpiresAt: 101
        )))
    }

    func commitInterruptedExecution(
        _ operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentReportV1 {
        let report = try await acceptStartAndMakeReport(operation)
        try await committer.beginOutputCapture()
        try await committer.persistTerminalDecision(.report(
            report, canonicalDigest: try canonicalHomebrewContainmentReportDigest(report)
        ))
        return report
    }

    func acceptStartAndMakeReport(
        _ operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentReportV1 {
        let target = operation.target
        let context = try HomebrewContainmentRemoteRecoveryContext(
            plan: .init(operation: .install, target: target, references: [target]),
            preState: HomebrewAuthoritativePackageState(entries: [])
        )
        try await committer.acceptStart(.init(
            operationID: operation.operationID,
            deliveryAttemptID: operation.deliveryAttemptID,
            canonicalOfferDigest: operation.canonicalOfferDigest,
            operation: operation.operation,
            target: target,
            policyIdentity: operation.policyIdentity,
            preStateDigest: context.preStateDigest,
            recoveryContext: context
        ))
        return HomebrewContainmentReportV1(
            executionId: operation.operationID.uuidString.lowercased(),
            operation: .install,
            target: target,
            effectiveRevision: operation.policyIdentity.effectiveRevision,
            authenticatedEnvelopeDigest: operation.policyIdentity.authenticatedEnvelopeDigest,
            planDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(context.planDigest),
            preStateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(context.preStateDigest),
            postStateDigest: nil,
            outcome: .containmentUnknown,
            unexpectedChanges: []
        )
    }

    func adapter(
        for operation: HomebrewContainmentRemoteOperation,
        expecting report: HomebrewContainmentReportV1,
        absentWitness: RemoteJournalFixture? = nil,
        delivery: @escaping @Sendable () throws -> Void = {}
    ) -> HomebrewContainmentRemoteOperationAdapter {
        let unexpected = UnexpectedRecoveryExecution()
        let recoveryCommitter: any HomebrewContainmentRemoteExecutionCommitting
        if let absentWitness {
            recoveryCommitter = RemoteJournalWitnessGap(
                current: committer, absent: absentWitness.committer, events: events
            )
        } else {
            recoveryCommitter = committer
        }
        return HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: latch,
            targetBindingProvider: RemoteBindingProvider(events: events, binding: operation.targetBinding),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(events: events, identity: operation.policyIdentity),
            runner: HomebrewContainmentCoordinator(
                policyProvider: unexpected,
                predictor: unexpected,
                stateCollector: unexpected,
                executor: unexpected,
                reportSink: HomebrewContainmentReportSink { [events, latch] submitted in
                    events.append("report")
                    #expect(submitted == report)
                    do {
                        let retained = try latch.pendingReport()
                        #expect(retained == report)
                    } catch {
                        Issue.record("could not read the latch during report delivery")
                    }
                    try delivery()
                },
                reportLatch: latch,
                mirrorAdmission: NoHomebrewMirrorAdmission()
            ),
            committer: recoveryCommitter
        )
    }
}

// Model a journal absent at the witness read only. Interrupted-output recovery
// still sees the accepted-start journal, so a second missing-file error cannot
// mask a failure to honour the nonthrowing refusal.
private struct RemoteJournalWitnessGap: HomebrewContainmentRemoteExecutionCommitting {
    let current: HomebrewRemoteOperationJournalCommitter
    let absent: HomebrewRemoteOperationJournalCommitter
    let events: RemoteEventLog

    func journalAuthority(for operationID: UUID) async throws -> HomebrewContainmentRemoteJournalAuthority {
        try await current.journalAuthority(for: operationID)
    }

    func recoverPendingReport(
        executionID: UUID, report: HomebrewContainmentReportV1, canonicalDigest: Data
    ) async throws -> HomebrewContainmentRemotePendingReportRecovery {
        let recovery = try await absent.recoverPendingReport(
            executionID: executionID, report: report, canonicalDigest: canonicalDigest
        )
        #expect(recovery == .unavailableOrCorrupt)
        events.append("witness-refused")
        return recovery
    }

    func recoverInterruptedOutputCapture() async throws -> HomebrewOperationOutputCapture? {
        try await current.recoverInterruptedOutputCapture()
    }

    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) async throws {
        try await current.acceptStart(context)
    }

    func persistPrelaunchFailure(_ context: HomebrewContainmentRemotePrelaunchFailureContext) async throws {
        try await current.persistPrelaunchFailure(context)
    }

    func persistTerminalDecision(_ decision: HomebrewContainmentRemoteTerminalDecision) async throws {
        try await current.persistTerminalDecision(decision)
    }

    func persistReportDelivery(report: HomebrewContainmentReportV1, canonicalDigest: Data) async throws {
        try await current.persistReportDelivery(report: report, canonicalDigest: canonicalDigest)
    }

    func deliverPendingResult() async throws {
        try await current.deliverPendingResult()
    }
}

private struct UnexpectedRecoveryExecution: HomebrewPolicyEnforcementContextProviding,
    HomebrewDependencyPlanPredicting, HomebrewAuthoritativeStateCollecting, HomebrewFixedOperationExecuting
{
    func enforcementContext() throws -> PolicyEnforcementContext { try unexpected() }
    func collect() throws -> HomebrewAuthoritativePackageState { try unexpected() }
    func predict(
        operation: HomebrewPolicyOperationV1, target: HomebrewPackageReferenceV1
    ) throws -> HomebrewDependencyPlanV2 { try unexpected() }
    func execute(
        operation: HomebrewPolicyOperationV1, target: HomebrewPackageReferenceV1
    ) throws { try unexpected() as Void }

    private func unexpected<Value>() throws -> Value {
        Issue.record("retained report recovery must not preflight or execute an operation")
        throw RemoteTestError.unavailable
    }
}

private let remoteUnrelatedExecutionID = UUID(
    uuidString: "10000000-0000-4000-8000-000000000299"
)!

private func remoteResultReceipt(for bytes: Data) throws -> Data {
    let result = try decodeOperationResultV1(bytes)
    return try JSONSerialization.data(withJSONObject: [
        "schemaId": OperationSchemaIDsV1.operation_result_receipt,
        "protocolVersion": 1,
        "operationId": result.operationId,
        "deliveryAttemptId": result.deliveryAttemptId,
        "offerDigest": result.offerDigest,
        "containmentReportDigest": result.containmentReportDigest,
        "outputManifestDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashOperationV1(.outputManifest(result.outputManifest))
        ),
        "targetState": "failed",
        "acceptedAt": 101,
    ], options: [.sortedKeys])
}

private struct CorruptRemoteLatch: HomebrewContainmentReportLatching {
    let events: RemoteEventLog
    func pendingReport() throws -> HomebrewContainmentReportV1? {
        events.append("latch-corrupt")
        throw RemoteTestError.unavailable
    }
    func retain(_ report: HomebrewContainmentReportV1) throws {}
    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {}
    func clear(_ report: HomebrewContainmentReportV1) throws {}
}

private struct RemoteBindingProvider: HomebrewContainmentRemoteTargetBindingProviding {
    let events: RemoteEventLog
    let binding: HomebrewContainmentRemoteTargetBinding
    func currentTargetBinding() -> HomebrewContainmentRemoteTargetBinding {
        events.append("binding")
        return binding
    }
}

private struct UnavailableRemoteBindingProvider:
    HomebrewContainmentRemoteTargetBindingProviding
{
    let events: RemoteEventLog
    func currentTargetBinding() throws -> HomebrewContainmentRemoteTargetBinding {
        events.append("binding-unavailable")
        throw RemoteTestError.unavailable
    }
}

private actor SequencedRemoteBindingProvider:
    HomebrewContainmentRemoteTargetBindingProviding
{
    let events: RemoteEventLog
    private var bindings: [HomebrewContainmentRemoteTargetBinding]

    init(
        events: RemoteEventLog,
        bindings: [HomebrewContainmentRemoteTargetBinding]
    ) {
        self.events = events
        self.bindings = bindings
    }

    func currentTargetBinding() throws -> HomebrewContainmentRemoteTargetBinding {
        events.append("binding")
        guard !bindings.isEmpty else { throw RemoteTestError.unavailable }
        return bindings.removeFirst()
    }
}

private struct RemotePolicyRefresher: HomebrewContainmentRemotePolicyRefreshing {
    let events: RemoteEventLog
    func refresh() { events.append("refresh") }
}

private struct UnavailableRemotePolicyRefresher:
    HomebrewContainmentRemotePolicyRefreshing
{
    let events: RemoteEventLog
    func refresh() throws {
        events.append("refresh-unavailable")
        throw RemoteTestError.unavailable
    }
}

private struct RemotePolicyIdentityProvider:
    HomebrewContainmentRemotePolicyIdentityProviding
{
    let events: RemoteEventLog
    let identity: HomebrewContainmentRemotePolicyIdentity
    func currentPolicyIdentity() -> HomebrewContainmentRemotePolicyIdentity {
        events.append("policy")
        return identity
    }
}

private struct UnavailableRemotePolicyIdentityProvider:
    HomebrewContainmentRemotePolicyIdentityProviding
{
    let events: RemoteEventLog
    func currentPolicyIdentity() throws -> HomebrewContainmentRemotePolicyIdentity {
        events.append("policy-unavailable")
        throw RemoteTestError.unavailable
    }
}

private struct RemoteRunner: HomebrewContainmentRemoteOperationRunning {
    let events: RemoteEventLog
    func flushPendingReport(
        remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    ) -> HomebrewContainmentExecutionResult? { nil }
    func executeRemote(
        _ operation: HomebrewContainmentRemoteOperation,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult {
        events.append("execute")
        try await committer.acceptStart(HomebrewContainmentRemoteStartContext(
            operationID: operation.operationID,
            deliveryAttemptID: operation.deliveryAttemptID,
            canonicalOfferDigest: operation.canonicalOfferDigest,
            operation: operation.operation,
            target: operation.target,
            policyIdentity: operation.policyIdentity,
            preStateDigest: Data(
                repeating: 0x44,
                count: Int(HomebrewContainmentReportV1Limits.digestBytes)
            )
        ))
        _ = try await committer.journalAuthority(for: operation.operationID)
        events.append("launch")
        return HomebrewContainmentExecutionResult(
            outcome: .executedContained,
            report: nil
        )
    }
}

private struct PendingRemoteRunner: HomebrewContainmentRemoteOperationRunning {
    let events: RemoteEventLog
    func flushPendingReport(
        remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    ) -> HomebrewContainmentExecutionResult? {
        events.append(remoteCommitter == nil ? "flush-local" : "flush-remote")
        return nil
    }
    func executeRemote(
        _ operation: HomebrewContainmentRemoteOperation,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) -> HomebrewContainmentExecutionResult {
        Issue.record("pending report must not execute")
        return HomebrewContainmentExecutionResult(outcome: .containmentUnknown, report: nil)
    }
}

private struct CapturingRemoteRunner: HomebrewContainmentRemoteOperationRunning {
    let events: RemoteEventLog

    func flushPendingReport(
        remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    ) -> HomebrewContainmentExecutionResult? { nil }

    func executeRemote(
        _ operation: HomebrewContainmentRemoteOperation,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult {
        try await committer.acceptStart(HomebrewContainmentRemoteStartContext(
            operationID: operation.operationID,
            deliveryAttemptID: operation.deliveryAttemptID,
            canonicalOfferDigest: operation.canonicalOfferDigest,
            operation: operation.operation,
            target: operation.target,
            policyIdentity: operation.policyIdentity,
            preStateDigest: Data(
                repeating: 0x44,
                count: Int(HomebrewContainmentReportV1Limits.digestBytes)
            )
        ))
        try await committer.beginOutputCapture()
        events.append("launch")
        return HomebrewContainmentExecutionResult(
            outcome: .executedContained,
            report: nil
        )
    }
}

private struct RemoteCommitter: HomebrewContainmentRemoteExecutionCommitting {
    let events: RemoteEventLog
    let phase: HomebrewContainmentRemoteJournalPhase

    init(
        events: RemoteEventLog,
        phase: HomebrewContainmentRemoteJournalPhase = .received
    ) {
        self.events = events
        self.phase = phase
    }
    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        events.append("journal")
        return remoteJournalAuthority(operationID: operationID, phase: phase)
    }
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        Issue.record("unexpected retained report recovery")
        return .unavailableOrCorrupt
    }
    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) {
        events.append("start")
    }
    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) {}
    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) {}
    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) {}
}

private actor RepeatRunCommitter: HomebrewContainmentRemoteExecutionCommitting {
    let events: RemoteEventLog
    let operation: HomebrewContainmentRemoteOperation
    private var phase: HomebrewContainmentRemoteJournalPhase
    private(set) var terminalDecisionCount = 0

    init(
        events: RemoteEventLog,
        operation: HomebrewContainmentRemoteOperation,
        phase: HomebrewContainmentRemoteJournalPhase = .received
    ) {
        self.events = events
        self.operation = operation
        self.phase = phase
    }

    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        events.append("journal")
        return HomebrewContainmentRemoteJournalAuthority(
            operationID: operation.operationID,
            deliveryAttemptID: operation.deliveryAttemptID,
            canonicalOfferDigest: operation.canonicalOfferDigest,
            phase: phase
        )
    }
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        Issue.record("unexpected retained report recovery")
        return .unavailableOrCorrupt
    }
    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) {
        events.append("start")
        phase = .startAccepted
    }
    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) {}
    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) {
        events.append("terminal")
        terminalDecisionCount += 1
        phase = .terminal
    }
    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) {}
}

private actor TerminalDecidingRemoteRunner: HomebrewContainmentRemoteOperationRunning {
    let events: RemoteEventLog
    private(set) var launchCount = 0

    init(events: RemoteEventLog) {
        self.events = events
    }

    func flushPendingReport(
        remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    ) -> HomebrewContainmentExecutionResult? { nil }
    func executeRemote(
        _ operation: HomebrewContainmentRemoteOperation,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult {
        try await committer.acceptStart(HomebrewContainmentRemoteStartContext(
            operationID: operation.operationID,
            deliveryAttemptID: operation.deliveryAttemptID,
            canonicalOfferDigest: operation.canonicalOfferDigest,
            operation: operation.operation,
            target: operation.target,
            policyIdentity: operation.policyIdentity,
            preStateDigest: remoteOfferDigest
        ))
        launchCount += 1
        events.append("launch")
        try await committer.persistTerminalDecision(.failure(
            HomebrewContainmentRemoteTerminalFailureContext(
                operationID: operation.operationID,
                deliveryAttemptID: operation.deliveryAttemptID,
                canonicalOfferDigest: operation.canonicalOfferDigest,
                failure: .authoritativeStateUnavailable
            )
        ))
        return HomebrewContainmentExecutionResult(
            outcome: .containmentUnknown,
            report: nil
        )
    }
}

enum RemoteJournalMismatch: CaseIterable, Equatable, Sendable {
    case operationID
    case deliveryAttemptID
    case offerDigest
}

private struct MismatchedJournalCommitter:
    HomebrewContainmentRemoteExecutionCommitting
{
    let events: RemoteEventLog
    let mismatch: RemoteJournalMismatch

    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        events.append("journal")
        return HomebrewContainmentRemoteJournalAuthority(
            operationID: mismatch == .operationID
                ? UUID(uuidString: "10000000-0000-4000-8000-000000000298")!
                : operationID,
            deliveryAttemptID: mismatch == .deliveryAttemptID
                ? UUID(uuidString: "40000000-0000-4000-8000-000000000298")!
                : remoteDeliveryAttemptID,
            canonicalOfferDigest: mismatch == .offerDigest
                ? Data(repeating: 0x99, count: remoteOfferDigest.count)
                : remoteOfferDigest,
            phase: .received
        )
    }
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery { .unavailableOrCorrupt }
    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) {}
    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) {}
    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) {}
    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) {}
}

private actor RecordingPrelaunchCommitter:
    HomebrewContainmentRemoteExecutionCommitting
{
    let events: RemoteEventLog
    private(set) var failures: [HomebrewContainmentRemotePrelaunchFailure] = []
    private(set) var startCount = 0
    private(set) var terminalFailures: [HomebrewContainmentRemoteTerminalFailure] = []

    init(events: RemoteEventLog) {
        self.events = events
    }

    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        events.append("journal")
        return remoteJournalAuthority(operationID: operationID)
    }
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        .remoteDecisionDurablyCommittedOrReplayed
    }
    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) {
        events.append("start")
        startCount += 1
    }
    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) {
        events.append("prelaunch-failure")
        failures.append(context.failure)
    }
    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) {
        if case .failure(let context) = decision {
            events.append("terminal-failure")
            terminalFailures.append(context.failure)
        }
    }
    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) {}
}

private enum RemoteTestError: Error {
    case unavailable
}

private func remoteBinding() -> HomebrewContainmentRemoteTargetBinding {
    HomebrewContainmentRemoteTargetBinding(
        endpointID: "20000000-0000-4000-8000-000000000001",
        deviceKeyID: "30000000-0000-4000-8000-000000000001",
        deviceKeyFingerprint: digestText(0x22),
        authorityVersion: 4
    )
}

private func remoteOperation() -> HomebrewContainmentRemoteOperation {
    HomebrewContainmentRemoteOperation(
        operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000202")!,
        deliveryAttemptID: remoteDeliveryAttemptID,
        canonicalOfferDigest: remoteOfferDigest,
        operation: .install,
        target: HomebrewPackageReferenceV1(
            kind: .formula,
            identity: "homebrew/core/git"
        ),
        targetBinding: remoteBinding(),
        policyIdentity: HomebrewContainmentRemotePolicyIdentity(
            effectiveRevision: 7,
            authenticatedEnvelopeDigest: digestText(0x11)
        )
    )
}

private func remoteJournalAuthority(
    operationID: UUID,
    phase: HomebrewContainmentRemoteJournalPhase = .received
) -> HomebrewContainmentRemoteJournalAuthority {
    HomebrewContainmentRemoteJournalAuthority(
        operationID: operationID,
        deliveryAttemptID: remoteDeliveryAttemptID,
        canonicalOfferDigest: remoteOfferDigest,
        phase: phase
    )
}

private let remoteDeliveryAttemptID = UUID(
    uuidString: "40000000-0000-4000-8000-000000000001"
)!
private let remoteOfferDigest = Data(
    repeating: 0x55,
    count: Int(HomebrewContainmentReportV1Limits.digestBytes)
)

private func remoteReport(executionID: UUID) throws -> HomebrewContainmentReportV1 {
    let report = HomebrewContainmentReportV1(
        executionId: executionID.uuidString.lowercased(),
        operation: .install,
        target: HomebrewPackageReferenceV1(
            kind: .formula,
            identity: "homebrew/core/git"
        ),
        effectiveRevision: 7,
        authenticatedEnvelopeDigest: digestText(0x11),
        planDigest: digestText(0x22),
        preStateDigest: digestText(0x33),
        postStateDigest: nil,
        outcome: .containmentUnknown,
        unexpectedChanges: []
    )
    _ = try buildHomebrewContainmentReportBytesV1(report)
    return report
}

private func digestText(_ byte: UInt8) -> String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(repeating: byte, count: Int(HomebrewContainmentReportV1Limits.digestBytes))
    )
}
