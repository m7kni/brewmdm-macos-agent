import BrewMDMProtocol
import Darwin
import Foundation
import Testing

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

    @Test("matching restart evidence is journalled before report clearance")
    func matchingPendingReportIsDecidedBeforeFlush() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let pending = try remoteReport(executionID: operation.operationID)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: PendingRemoteLatch(events: events, report: pending),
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
            committer: RecordingPendingCommitter(events: events)
        )

        #expect(try await adapter.run(operation) == .recoveredPendingReport)
        #expect(events.values == [
            "gate-acquire", "journal", "latch",
            "decision-\(operation.operationID.uuidString.lowercased())",
            "recover-output", "persist-output", "deliver-output", "flush-remote", "gate-release",
        ])
    }

    @Test("report A journal recovery precedes flush while offer B is supplied")
    func priorOperationReportIsRecoveredBeforeCurrentOffer() async throws {
        let events = RemoteEventLog()
        let operationB = remoteOperation()
        let operationA = UUID(uuidString: "10000000-0000-4000-8000-000000000299")!
        let pending = try remoteReport(executionID: operationA)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: PendingRemoteLatch(events: events, report: pending),
            targetBindingProvider: RemoteBindingProvider(
                events: events,
                binding: operationB.targetBinding
            ),
            policyRefresher: RemotePolicyRefresher(events: events),
            policyIdentityProvider: RemotePolicyIdentityProvider(
                events: events,
                identity: operationB.policyIdentity
            ),
            runner: PendingRemoteRunner(events: events),
            committer: RecordingPendingCommitter(events: events)
        )

        #expect(try await adapter.run(operationB) == .recoveredPendingReport)
        #expect(events.values == [
            "gate-acquire", "journal", "latch",
            "decision-\(operationA.uuidString.lowercased())",
            "recover-output", "persist-output", "deliver-output", "flush-remote", "gate-release",
        ])
    }

    @Test("a local or scheduled record is delivered without a journal witness")
    func localRecordIsDeliveredWithoutJournalWitness() async throws {
        let events = RemoteEventLog()
        let journal = try RemoteJournalFixture()
        let operation = try journal.persistOffer()
        let pending = try remoteReport(executionID: remoteUnrelatedExecutionID)
        let adapter = pendingRecordAdapter(
            events: events,
            operation: operation,
            origin: .localOrScheduled,
            report: pending,
            committer: journal.committer
        )

        #expect(try await adapter.run(operation) == .recoveredPendingReport)
        #expect(events.values == [
            "gate-acquire", "latch", "flush-local", "gate-release",
        ])
    }

    @Test("the production journal refuses a remote record it did not commit")
    func remoteRecordWithoutJournalWitnessIsNotDelivered() async throws {
        for origin in [
            HomebrewContainmentReportOrigin.remote(operationID: remoteUnrelatedExecutionID),
            .remote(operationID: nil),
        ] {
            let events = RemoteEventLog()
            let journal = try RemoteJournalFixture()
            let operation = try journal.persistOffer()
            let pending = try remoteReport(executionID: remoteUnrelatedExecutionID)
            let adapter = pendingRecordAdapter(
                events: events,
                operation: operation,
                origin: origin,
                report: pending,
                committer: journal.committer
            )

            #expect(try await adapter.run(operation) == .reportRecoveryUnavailableOrCorrupt)
            #expect(events.values == ["gate-acquire", "latch", "gate-release"])
        }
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

    @Test("terminal journal with a pending report recovers then returns terminal replay")
    func terminalJournalPendingReportNeverLaunches() async throws {
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let pending = try remoteReport(executionID: operation.operationID)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: PendingRemoteLatch(events: events, report: pending),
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
            "gate-acquire", "journal", "latch", "flush-remote", "gate-release",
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
        let events = RemoteEventLog()
        let operation = remoteOperation()
        let pending = try remoteReport(executionID: operation.operationID)
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: RemoteGate(events: events),
            reportLatch: PendingRemoteLatch(events: events, report: pending),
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
            committer: UnavailableRecoveryCommitter(events: events)
        )

        #expect(
            try await adapter.run(operation) == .reportRecoveryUnavailableOrCorrupt
        )
        #expect(events.values == [
            "gate-acquire", "journal", "latch", "recovery-unavailable",
            "gate-release",
        ])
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

private struct PendingRemoteLatch: HomebrewContainmentReportLatching {
    let events: RemoteEventLog
    let report: HomebrewContainmentReportV1
    func pendingReport() -> HomebrewContainmentReportV1? {
        events.append("latch")
        return report
    }
    func retain(_ report: HomebrewContainmentReportV1) throws {}
    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {}
    func clear(_ report: HomebrewContainmentReportV1) throws {}
}

private struct OriginRemoteLatch: HomebrewContainmentReportLatching {
    let events: RemoteEventLog
    let record: HomebrewContainmentRetainedReport
    func pendingReport() -> HomebrewContainmentReportV1? { record.report }
    func pendingRecord() -> HomebrewContainmentRetainedReport? {
        events.append("latch")
        return record
    }
    func retain(_ report: HomebrewContainmentReportV1) throws {}
    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {}
    func clear(_ report: HomebrewContainmentReportV1) throws {}
}

private final class RemoteJournalFixture: @unchecked Sendable {
    let directory: URL
    let committer: HomebrewRemoteOperationJournalCommitter

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-adapter-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chmod(directory.path, S_IRWXU) == 0 else { throw RemoteJournalFixtureError.unavailable }
        committer = HomebrewRemoteOperationJournalCommitter(
            journal: DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path),
            client: HomebrewRemoteOperationClient(
                ports: HomebrewRemoteOperationHTTPPorts(
                    receiveOffer: { nil },
                    acknowledge: { _ in Data() },
                    start: { _ in Data() },
                    outputChunk: { _ in Data() },
                    result: { _ in Data() }
                ),
                now: { 100 },
                wait: { _ in }
            ),
            now: { 100 }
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
}

private enum RemoteJournalFixtureError: Error {
    case unavailable
}

private let remoteUnrelatedExecutionID = UUID(
    uuidString: "10000000-0000-4000-8000-000000000299"
)!

private func pendingRecordAdapter(
    events: RemoteEventLog,
    operation: HomebrewContainmentRemoteOperation,
    origin: HomebrewContainmentReportOrigin,
    report: HomebrewContainmentReportV1,
    committer: HomebrewRemoteOperationJournalCommitter
) -> HomebrewContainmentRemoteOperationAdapter {
    HomebrewContainmentRemoteOperationAdapter(
        invocationGate: RemoteGate(events: events),
        reportLatch: OriginRemoteLatch(
            events: events,
            record: HomebrewContainmentRetainedReport(report: report, origin: origin)
        ),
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
        committer: committer
    )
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
        .remoteDecisionDurablyCommittedOrReplayed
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
        .remoteDecisionDurablyCommittedOrReplayed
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

private struct UnavailableRecoveryCommitter:
    HomebrewContainmentRemoteExecutionCommitting
{
    let events: RemoteEventLog
    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        events.append("journal")
        return remoteJournalAuthority(operationID: operationID, phase: .startAccepted)
    }
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        events.append("recovery-unavailable")
        return .unavailableOrCorrupt
    }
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

private struct RecordingPendingCommitter: HomebrewContainmentRemoteExecutionCommitting {
    let events: RemoteEventLog
    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        events.append("journal")
        return remoteJournalAuthority(operationID: operationID, phase: .startAccepted)
    }
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        events.append("decision-\(executionID.uuidString.lowercased())")
        return .remoteDecisionDurablyCommittedOrReplayed
    }
    func recoverInterruptedOutputCapture() -> HomebrewOperationOutputCapture? {
        events.append("recover-output")
        return HomebrewOperationOutputCapture(
            summary: OperationOutputSummaryV1(
                stdoutCategories: [], stderrCategories: [], termination: "io-failed"
            ),
            truncated: true,
            succeeded: false
        )
    }
    func persistOutputCapture(_ capture: HomebrewOperationOutputCapture) {
        events.append("persist-output")
    }
    func deliverPendingOutput() {
        events.append("deliver-output")
    }
    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) {
        Issue.record("pending report must not start")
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
