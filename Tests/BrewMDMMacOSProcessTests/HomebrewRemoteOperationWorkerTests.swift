import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("remote operation worker")
struct HomebrewRemoteOperationWorkerTests {
    @Test("a command offer never enters the mutation coordinator")
    func commandOfferBypassesMutationRunner() async throws {
        let command = try workerCommandOffer()
        let fixture = try WorkerFixture(
            poll: { Issue.record("mutation poll must not run after a command offer"); return nil },
            commandPoll: { command }
        )
        let events = WorkerEvents()
        let worker = fixture.worker(
            runner: WorkerRunner(journal: nil, events: events, disposition: .terminalReplay),
            commandWorker: WorkerCommandRunner(events: events)
        )

        let outcome = await worker.runCycle()
        let values = await events.values
        #expect(outcome == .operationProcessed)
        #expect(values == ["command"])
    }

    @Test("a command whose report was given up does not hide the mutation poll")
    func givenUpCommandLetsTheMutationPollRun() async throws {
        let command = try workerCommandOffer()
        let fixture = try WorkerFixture(poll: { nil }, commandPoll: { command })
        let events = WorkerEvents()
        let worker = fixture.worker(
            runner: WorkerRunner(journal: nil, events: events, disposition: .terminalReplay),
            commandWorker: WorkerCommandRunner(events: events, givenUp: true)
        )

        let outcome = await worker.runCycle()

        #expect(outcome == .immediateRepoll)
        #expect(await fixture.events.values == ["receive"])
        #expect(await events.values.isEmpty)
    }

    @Test("a stalled telemetry delivery cannot delay or alter a read-only command invocation")
    func stalledTelemetryDoesNotBlockCommandInvocation() async throws {
        let command = try workerCommandOffer()
        let fixture = try WorkerFixture(
            poll: { Issue.record("mutation poll must not run after a command offer"); return nil },
            commandPoll: { command }
        )
        let events = WorkerEvents()
        let telemetry = BlockingCommandTelemetryReporter()
        let worker = HomebrewRemoteOperationWorker(
            client: fixture.client,
            committer: fixture.committer,
            runner: WorkerRunner(journal: nil, events: events, disposition: .terminalReplay),
            commandWorker: WorkerCommandRunner(events: events),
            commandTelemetryReporter: { offer in await telemetry.report(offer) }
        )

        #expect(await worker.runCycle() == .operationProcessed)
        #expect(await events.values == ["command"])
        await telemetry.waitUntilCalled()
        await telemetry.release()
    }

    @Test("an empty offer reception returns immediate retry without creating a journal")
    func emptyReceptionImmediatelyRetries() async throws {
        let fixture = try WorkerFixture(poll: { nil })

        #expect(await fixture.worker(runner: WorkerRunner(
            journal: nil, events: fixture.events, disposition: .terminalReplay
        )).runCycle() == .immediateRepoll)
        #expect(try fixture.journal.read() == nil)
        #expect(await fixture.events.values == ["receive"])
    }

    @Test("an already-running idle worker acknowledges only the revision it converges to")
    func idleWorkerConvergesPolicyAndAcknowledgesLatestRevision() async throws {
        // Catches the broken implementation where an idle daemon repolls offers without refreshing policy.
        let fixture = try WorkerFixture(poll: { nil })
        let acknowledgements = DrainedPolicyAcknowledgements()
        await acknowledgements.markDelivered(revision: 1)
        #expect(await acknowledgements.pendingRevisions.isEmpty)
        let refresher = LatestRevisionPolicyRefresher(
            deliveredRevisions: [2, 3],
            acknowledgements: acknowledgements,
            events: fixture.events
        )
        let worker = fixture.worker(
            runner: WorkerRunner(journal: nil, events: fixture.events, disposition: .terminalReplay),
            policyConvergenceRefresher: refresher
        )

        #expect(await worker.runCycle() == .immediateRepoll)
        #expect(await acknowledgements.pendingRevisions == [3])
        #expect(await fixture.events.values == ["policy-refresh", "receive"])
    }

    @Test("a permanently refusing tap still gives policy convergence one opportunity per cycle")
    func refusingTapCannotStarvePolicyConvergence() async throws {
        // Catches drain-first ordering where a stuck tap prevents every later
        // policy refresh opportunity in the shared worker.
        let fixture = try WorkerFixture(poll: { nil })
        let refresher = CountingWorkerPolicyConvergenceRefresher()
        let worker = HomebrewRemoteOperationWorker(
            client: fixture.client, committer: fixture.committer,
            runner: WorkerRunner(journal: nil, events: fixture.events, disposition: .terminalReplay),
            tapWorker: RefusingTapWorker(), policyConvergenceRefresher: refresher
        )
        for _ in 0 ..< 3 {
            #expect(await worker.runCycle() == .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds))
        }
        #expect(await refresher.count == 3)
    }

    @Test("a suspended real tap transition still gives policy convergence one opportunity per cycle")
    func suspendedRealTapTransitionCannotStarvePolicyConvergence() async throws {
        let fixture = try WorkerFixture(poll: { Issue.record("must not poll while tap is suspended"); return nil })
        let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-tap-suspended-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let containment = SuspendedTapContainment()
        let tapWorker = TapOperationJournalWorker(
            journal: TapOperationJournal(store: DarwinTapOperationJournal(testDirectory: directory.path)),
            client: HomebrewRemoteOperationClient(ports: .init(
                receiveOffer: { nil }, acknowledge: { _ in Data() }, start: { _ in Data() },
                outputChunk: { _ in Data() }, result: { _ in Data() }
            ), now: { 2 }, wait: { _ in }),
            containment: containment, now: { 2 }
        )
        let offer = try suspendedTapOffer()
        let offerBytes = try JSONEncoder().encode(offer)
        #expect(await tapWorker.run(offer, exactOfferBytes: offerBytes))
        await containment.waitUntilPrepareBegins()

        let refresher = CountingWorkerPolicyConvergenceRefresher()
        let worker = HomebrewRemoteOperationWorker(
            client: fixture.client, committer: fixture.committer,
            runner: WorkerRunner(journal: nil, events: fixture.events, disposition: .terminalReplay),
            tapWorker: tapWorker, policyConvergenceRefresher: refresher
        )
        for _ in 0 ..< 3 {
            #expect(await worker.runCycle() == .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds))
        }
        #expect(await refresher.count == 3)
        #expect(await containment.prepareCount == 1)
    }

    @Test("a received offer is durable before the adapter receives it")
    func offerIsPersistedBeforeAdapterRun() async throws {
        let fixture = try WorkerFixture(poll: { try fixtureOffer() })
        let runner = WorkerRunner(
            journal: fixture.journal,
            events: fixture.events,
            disposition: .terminalReplay
        )

        #expect(await fixture.worker(runner: runner).runCycle() == .operationProcessed)
        #expect(await fixture.events.values == ["receive", "run-received"])
    }

    @Test("a preexisting journal runs before another offer is received")
    func recoveredJournalPrecedesPoll() async throws {
        let fixture = try WorkerFixture(poll: { nil })
        _ = try fixture.committer.persistReceivedOffer(fixture.offer)
        let runner = WorkerRunner(
            journal: fixture.journal,
            events: fixture.events,
            disposition: .terminalReplay
        )

        #expect(await fixture.worker(runner: runner).runCycle() == .immediateRepoll)
        #expect(await fixture.events.values == ["run-received", "receive"])
    }

    @Test("an unresolved recovered operation waits at the protocol recovery cadence")
    func unresolvedRecoveryDoesNotPollAhead() async throws {
        let fixture = try WorkerFixture(poll: { Issue.record("must not poll unresolved journal"); return nil })
        _ = try fixture.committer.persistReceivedOffer(fixture.offer)
        let runner = WorkerRunner(
            journal: fixture.journal,
            events: fixture.events,
            disposition: .reportRecoveryUnavailableOrCorrupt
        )

        #expect(await fixture.worker(runner: runner).runCycle()
            == .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds))
        #expect(await fixture.events.values == ["run-received"])
    }

    @Test("an obsolete recovery state permanently refuses without execution, polling, or terminalization")
    func obsoleteRecoveryStateIsRetainedAndPermanentlyRefused() async throws {
        let fixture = try WorkerFixture(
            poll: { Issue.record("must not poll past an obsolete recovery state"); return nil }
        )
        try await fixture.persistStartAccepted()
        let retainedBytes = try fixture.replaceRecoveryStateV2WithV1()
        let runner = WorkerRunner(
            journal: fixture.journal,
            events: fixture.events,
            disposition: .terminalReplay
        )

        #expect(await fixture.worker(runner: runner).runCycle() == .unsupportedRecoveryVersion)
        #expect(try Data(contentsOf: fixture.journalURL) == retainedBytes)
        #expect(throws: HomebrewRemoteOperationJournalError.unsupportedRecoveryVersion) {
            try fixture.journal.read()
        }
        let retainedObject = try #require(
            JSONSerialization.jsonObject(with: retainedBytes) as? [String: Any]
        )
        let recoveryContext = try #require(
            (retainedObject["recoveryContext"] as? String).flatMap { Data(base64Encoded: $0) }
        )
        #expect(throws: HomebrewContainmentCoordinatorError.invalidState) {
            try HomebrewContainmentRemoteRecoveryContext(
                canonicalBytes: recoveryContext
            )
        }
        let record = try decodeOperationJournalRecordV1(try #require(
            (retainedObject["record"] as? String).flatMap { Data(base64Encoded: $0) }
        ))
        #expect(record.phase == "start-accepted")
        #expect(record.terminalDisposition == nil)
        #expect(await fixture.events.values.isEmpty)
    }

    @Test("a crash-recovered pending failure blocks the adapter and poll until delivery")
    func pendingFailureTransportFailureBlocksPoll() async throws {
        let fixture = try WorkerFixture(
            poll: { Issue.record("must not poll before failure receipt"); return nil },
            failure: { _ in throw WorkerFixtureError.unavailable }
        )
        try await fixture.persistPrelaunchPolicyChangedFailure()
        let runner = WorkerRunner(
            journal: nil, events: fixture.events, disposition: .terminalReplay
        )

        #expect(await fixture.worker(runner: runner).runCycle()
            == .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds))
        let events = await fixture.events.values
        #expect(events == Array(
            repeating: "failure", count: Int(OperationTransportLimitsV1.maximumDeliveryAttempts)
        ))
    }

    @Test("a durable failure receipt is delivered before the next poll")
    func failureReceiptPrecedesNextPoll() async throws {
        let fixture = try WorkerFixture(
            poll: { nil },
            failure: { try workerFailureReceipt(for: $0) }
        )
        try await fixture.persistPrelaunchPolicyChangedFailure()

        #expect(await fixture.worker(runner: WorkerRunner(
            journal: nil, events: fixture.events, disposition: .terminalReplay
        )).runCycle() == .immediateRepoll)
        #expect(await fixture.events.values == ["failure", "receive"])
    }

    @Test("a post-recovery terminal failure blocks a successor offer before polling")
    func recoveredPostStartFailureBlocksPoll() async throws {
        let fixture = try WorkerFixture(
            poll: { Issue.record("must not poll unresolved post-start failure"); return nil },
            failure: { _ in throw WorkerFixtureError.unavailable }
        )
        try await fixture.persistStartAccepted()
        let runner = PostStartFailureRunner(
            committer: fixture.committer, offer: fixture.offer, events: fixture.events
        )

        #expect(await fixture.worker(runner: runner).runCycle()
            == .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds))
        let events = await fixture.events.values
        #expect(events.first == "run-start")
        #expect(events.dropFirst().allSatisfy { $0 == "failure" })
        let envelope = try #require(try fixture.journal.read())
        #expect(try decodeOperationJournalRecordV1(envelope.record).terminalDisposition
            == "post-start-failed")
        #expect(envelope.failureReceipt == nil)

        // A new client/committer represents restart recovery and must replay
        // the durable bytes rather than reconstructing a failure message.
        let bodies = WorkerBodies()
        let restartedClient = HomebrewRemoteOperationClient(
            ports: HomebrewRemoteOperationHTTPPorts(
                receiveOffer: { nil }, acknowledge: { _ in Data() }, start: { _ in Data() },
                outputChunk: { _ in Data() }, result: { _ in Data() }, failure: { bytes in
                    await bodies.append(bytes)
                    return try workerFailureReceipt(for: bytes)
                }
            ),
            now: { 100 }, wait: { _ in }
        )
        let restarted = HomebrewRemoteOperationJournalCommitter(
            journal: fixture.journal, client: restartedClient, now: { 100 }
        )
        let durableRequest = try #require(envelope.failureRequest)
        try await restarted.deliverPendingFailure()
        #expect(await bodies.values == [durableRequest])
        #expect(try #require(try fixture.journal.read()).failureReceipt != nil)
    }
}

private struct RefusingTapWorker: HomebrewRemoteTapWorkerRunning {
    func drain() async -> Bool { false }
    func run(_: TapOperationOfferV1, exactOfferBytes _: Data) async -> Bool { false }
    func policyConvergenceOpportunity(_ action: @escaping @Sendable () async -> Void) async throws { await action() }
}

private actor CountingWorkerPolicyConvergenceRefresher: HomebrewRemotePolicyConvergenceRefreshing {
    private(set) var count = 0
    func refresh() async { count += 1 }
}

private actor SuspendedTapContainment: TapOperationContainmentCoordinating {
    private let entered = AsyncStream<Void>.makeStream()
    private let neverReleased = AsyncStream<Void>.makeStream()
    private(set) var prepareCount = 0

    func prepare(_: TapOperationOfferV1) async throws -> Data {
        prepareCount += 1
        entered.continuation.yield()
        for await _ in neverReleased.stream { break }
        return Data(repeating: 0x66, count: 32)
    }
    func waitUntilPrepareBegins() async { for await _ in entered.stream { break } }
    func reserveUnknownReport(for _: TapOperationOfferV1) async throws -> Data { throw WorkerFixtureError.unavailable }
    func preStateChangedReport(for _: TapOperationOfferV1, savedPreState _: Data, fixedPlanBytes _: Data) async throws -> Data { throw WorkerFixtureError.unavailable }
    func launch(_: TapOperationOfferV1, acceptedStartPreState _: Data, fixedPlanBytes _: Data) async throws -> Data { throw WorkerFixtureError.unavailable }
    func recover(_: TapOperationOfferV1, reservedUnknownReport _: Data) async throws -> Data { throw WorkerFixtureError.unavailable }
    func deliver(_: Data, offer _: TapOperationOfferV1) async throws { throw WorkerFixtureError.unavailable }
}

private func suspendedTapOffer() throws -> TapOperationOfferV1 {
    let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x11, count: 32))
    return try buildTapOperationOfferV1(.init(
        operationId: "10000000-0000-4000-8000-000000000001",
        deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
        requestDigest: digest,
        targetBinding: .init(endpointId: "30000000-0000-4000-8000-000000000001", deviceKeyId: "40000000-0000-4000-8000-000000000001", deviceKeyFingerprint: digest, authorityVersion: 1),
        tap: .init(name: "acme/tools", gitRemoteURL: "https://github.com/acme/homebrew-tools"),
        policyIdentity: .init(effectiveRevision: 1, authenticatedEnvelopeDigest: digest),
        offeredAt: 1, leaseExpiresAt: 100
    ))
}

private final class WorkerFixture: @unchecked Sendable {
    let directory: URL
    let journal: DarwinHomebrewRemoteOperationJournal
    let committer: HomebrewRemoteOperationJournalCommitter
    let client: HomebrewRemoteOperationClient
    let offer: OperationOfferV1
    let events = WorkerEvents()
    var journalURL: URL {
        directory.appending(path: "homebrew-remote-operation.v1")
    }

    init(
        poll: @escaping @Sendable () async throws -> OperationOfferV1?,
        commandPoll: @escaping @Sendable () async throws -> CommandOfferV1? = { nil },
        failure: @escaping @Sendable (Data) async throws -> Data = { try workerFailureReceipt(for: $0) }
    ) throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-worker-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chmod(directory.path, S_IRWXU) == 0 else { throw WorkerFixtureError.unavailable }
        journal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path)
        offer = try fixtureOffer()
        let ports = HomebrewRemoteOperationHTTPPorts(
            receiveCommandOffer: { try await commandPoll().map { try JSONEncoder().encode($0) } },
            receiveOffer: { [events] in
                await events.append("receive")
                return try await poll().map { try JSONEncoder().encode($0) }
            },
            acknowledge: { _ in Data() }, start: { _ in Data() },
            outputChunk: { _ in Data() }, result: { _ in Data() },
            failure: { [events] bytes in
                await events.append("failure")
                return try await failure(bytes)
            }
        )
        client = HomebrewRemoteOperationClient(ports: ports, now: { 100 }, wait: { _ in })
        committer = HomebrewRemoteOperationJournalCommitter(
            journal: journal, client: client, now: { 100 }
        )
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func worker(
        runner: any HomebrewRemoteOperationWorkerRunning,
        commandWorker: any HomebrewRemoteCommandWorkerRunning = WorkerCommandRunner(events: nil),
        policyConvergenceRefresher: any HomebrewRemotePolicyConvergenceRefreshing =
            NoopWorkerPolicyConvergenceRefresher()
    ) -> HomebrewRemoteOperationWorker {
        HomebrewRemoteOperationWorker(
            client: client,
            committer: committer,
            runner: runner,
            commandWorker: commandWorker,
            policyConvergenceRefresher: policyConvergenceRefresher
        )
    }

    func persistPrelaunchPolicyChangedFailure() async throws {
        _ = try committer.persistReceivedOffer(offer)
        try await committer.persistPrelaunchFailure(.init(
            operationID: UUID(uuidString: offer.operationId)!,
            deliveryAttemptID: UUID(uuidString: offer.deliveryAttemptId)!,
            canonicalOfferDigest: try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                offer.offerDigest, expectedByteCount: Int(CommandLimitsV1.digestBytes)
            ),
            failure: .policyChanged
        ))
    }

    func persistStartAccepted() async throws {
        _ = try committer.persistReceivedOffer(offer)
        let setupClient = HomebrewRemoteOperationClient(
            ports: HomebrewRemoteOperationHTTPPorts(
                receiveOffer: { nil },
                acknowledge: { try workerAcknowledgementReceipt(for: $0) },
                start: { try workerStartReceipt(for: $0) },
                outputChunk: { _ in Data() }, result: { _ in Data() }
            ),
            now: { 100 }, wait: { _ in }
        )
        let setup = HomebrewRemoteOperationJournalCommitter(
            journal: journal, client: setupClient, now: { 100 }
        )
        let target = offer.target
        let context = try HomebrewContainmentRemoteRecoveryContext(
            plan: .init(operation: offer.operation, target: target, references: [target]),
            preState: HomebrewAuthoritativePackageState(entries: [])
        )
        try await setup.acceptStart(.init(
            operationID: UUID(uuidString: offer.operationId)!,
            deliveryAttemptID: UUID(uuidString: offer.deliveryAttemptId)!,
            canonicalOfferDigest: try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                offer.offerDigest, expectedByteCount: Int(CommandLimitsV1.digestBytes)
            ),
            operation: .install, target: target,
            policyIdentity: .init(
                effectiveRevision: offer.policyIdentity.effectiveRevision,
                authenticatedEnvelopeDigest: offer.policyIdentity.authenticatedEnvelopeDigest
            ),
            preStateDigest: context.preStateDigest, recoveryContext: context
        ))
    }

    func replaceRecoveryStateV2WithV1() throws -> Data {
        let envelope = try #require(try journal.read())
        var recoveryContext = try #require(envelope.recoveryContext)
        let v2 = Data("brewmdm.homebrew-authoritative-state-recovery/v2".utf8)
        let v1 = Data("brewmdm.homebrew-authoritative-state-recovery/v1".utf8)
        let range = try #require(recoveryContext.range(of: v2))
        recoveryContext.replaceSubrange(range, with: v1)

        var object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: journalURL)) as? [String: Any]
        )
        object["recoveryContext"] = recoveryContext.base64EncodedString()
        object["integrity"] = try workerJournalIntegrity(
            envelope: envelope,
            recoveryContext: recoveryContext
        ).base64EncodedString()
        let retained = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try retained.write(to: journalURL, options: .atomic)
        guard chmod(journalURL.path, S_IRUSR | S_IWUSR) == 0 else {
            throw WorkerFixtureError.unavailable
        }
        return retained
    }
}

private func workerJournalIntegrity(
    envelope: JournalEnvelopeV1,
    recoveryContext: Data
) throws -> Data {
    try WorkerJournalUnsignedEnvelope(
        schema: envelope.schema,
        version: envelope.version,
        record: envelope.record,
        offer: envelope.offer,
        preflightRecord: envelope.preflightRecord,
        acknowledgementRequest: envelope.acknowledgementRequest,
        acknowledgementReceipt: envelope.acknowledgementReceipt,
        startRequest: envelope.startRequest,
        startReceipt: envelope.startReceipt,
        recoveryContext: recoveryContext,
        report: envelope.report,
        outputManifest: envelope.outputManifest,
        outputChunk: envelope.outputChunk,
        outputChunkReceipt: envelope.outputChunkReceipt,
        resultPriorRecord: envelope.resultPriorRecord,
        result: envelope.result,
        resultReceipt: envelope.resultReceipt,
        failureRequest: envelope.failureRequest,
        failureReceipt: envelope.failureReceipt
    ).sha256()
}

private struct WorkerJournalUnsignedEnvelope: Encodable {
    let schema: String
    let version: UInt64
    let record: Data
    let offer: Data
    let preflightRecord: Data?
    let acknowledgementRequest: Data?
    let acknowledgementReceipt: Data?
    let startRequest: Data?
    let startReceipt: Data?
    let recoveryContext: Data?
    let report: Data?
    let outputManifest: Data?
    let outputChunk: Data?
    let outputChunkReceipt: Data?
    let resultPriorRecord: Data?
    let result: Data?
    let resultReceipt: Data?
    let failureRequest: Data?
    let failureReceipt: Data?

    enum CodingKeys: String, CodingKey {
        case schema, version, record, offer, preflightRecord, acknowledgementRequest
        case acknowledgementReceipt, startRequest, startReceipt, recoveryContext, report
        case outputManifest, outputChunk, outputChunkReceipt, resultPriorRecord, result
        case resultReceipt, failureRequest, failureReceipt
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(version, forKey: .version)
        try container.encode(record, forKey: .record)
        try container.encode(offer, forKey: .offer)
        let optionalFields: [(CodingKeys, Data?)] = [
            (.preflightRecord, preflightRecord),
            (.acknowledgementRequest, acknowledgementRequest),
            (.acknowledgementReceipt, acknowledgementReceipt),
            (.startRequest, startRequest),
            (.startReceipt, startReceipt),
            (.recoveryContext, recoveryContext),
            (.report, report),
            (.outputManifest, outputManifest),
            (.outputChunk, outputChunk),
            (.outputChunkReceipt, outputChunkReceipt),
            (.resultPriorRecord, resultPriorRecord),
            (.result, result),
            (.resultReceipt, resultReceipt),
            (.failureRequest, failureRequest),
            (.failureReceipt, failureReceipt),
        ]
        for (key, value) in optionalFields {
            if let value {
                try container.encode(value, forKey: key)
            } else {
                try container.encodeNil(forKey: key)
            }
        }
    }

    func sha256() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data(SHA256.hash(data: try encoder.encode(self)))
    }
}

private struct WorkerRunner: HomebrewRemoteOperationWorkerRunning {
    let journal: DarwinHomebrewRemoteOperationJournal?
    let events: WorkerEvents
    let disposition: HomebrewContainmentRemoteOperationDisposition

    func run(
        _ operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        if let journal {
            let envelope = try #require(try journal.read())
            #expect(try decodeOperationJournalRecordV1(envelope.record).phase == "received")
            await events.append("run-received")
        } else {
            await events.append("run")
        }
        return disposition
    }
}

private struct WorkerCommandRunner: HomebrewRemoteCommandWorkerRunning {
    let events: WorkerEvents?
    var givenUp = false

    func hasGivenUp(_: CommandOfferV1) -> Bool { givenUp }

    func drain() async -> Bool { true }

    func run(_: CommandOfferV1) async -> Bool {
        if let events { await events.append("command") }
        return true
    }
}

private struct NoopWorkerPolicyConvergenceRefresher:
    HomebrewRemotePolicyConvergenceRefreshing
{
    func refresh() async {}
}

private actor DrainedPolicyAcknowledgements {
    private var delivered: Set<UInt64> = []
    private var pending: [UInt64] = []

    func markDelivered(revision: UInt64) {
        delivered.insert(revision)
        pending.removeAll { $0 == revision }
    }

    func recordConverged(revision: UInt64) {
        guard !delivered.contains(revision), !pending.contains(revision) else { return }
        pending.append(revision)
    }

    var pendingRevisions: [UInt64] { pending }
}

private struct LatestRevisionPolicyRefresher: HomebrewRemotePolicyConvergenceRefreshing {
    let deliveredRevisions: [UInt64]
    let acknowledgements: DrainedPolicyAcknowledgements
    let events: WorkerEvents

    func refresh() async {
        await events.append("policy-refresh")
        if let convergedRevision = deliveredRevisions.last {
            await acknowledgements.recordConverged(revision: convergedRevision)
        }
    }
}

private struct PostStartFailureRunner: HomebrewRemoteOperationWorkerRunning {
    let committer: HomebrewRemoteOperationJournalCommitter
    let offer: OperationOfferV1
    let events: WorkerEvents

    func run(
        _ operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        await events.append("run-start")
        try await committer.persistTerminalDecision(.failure(.init(
            operationID: operation.operationID, deliveryAttemptID: operation.deliveryAttemptID,
            canonicalOfferDigest: operation.canonicalOfferDigest,
            failure: .reportConstructionOrReservationUnavailable
        )))
        return .terminalReplay
    }
}

private actor WorkerEvents {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

private actor BlockingCommandTelemetryReporter {
    private var called = false
    private var calledWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func report(_: CommandOfferV1) async {
        called = true
        calledWaiters.forEach { $0.resume() }
        calledWaiters.removeAll()
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilCalled() async {
        guard !called else { return }
        await withCheckedContinuation { calledWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor WorkerBodies {
    private(set) var values: [Data] = []
    func append(_ value: Data) { values.append(value) }
}

private enum WorkerFixtureError: Error { case unavailable }

func workerFailureReceipt(for bytes: Data) throws -> Data {
    let request = try decodeOperationFailureRequestV1(bytes)
    return try JSONSerialization.data(withJSONObject: [
        "schemaId": OperationSchemaIDsV1.operation_failure_receipt,
        "protocolVersion": 1,
        "operationId": request.operationId,
        "deliveryAttemptId": request.deliveryAttemptId,
        "offerDigest": request.offerDigest,
        "journalDigest": request.journalDigest,
        "stage": request.stage,
        "failureReason": request.failureReason,
        "targetState": "failed",
        "acceptedAt": 101,
    ], options: [.sortedKeys])
}

private func workerAcknowledgementReceipt(for bytes: Data) throws -> Data {
    let request = try decodeOperationAcknowledgementRequestV1(bytes)
    return try JSONSerialization.data(withJSONObject: [
        "schemaId": OperationSchemaIDsV1.operation_acknowledgement_receipt,
        "protocolVersion": 1, "operationId": request.operationId,
        "deliveryAttemptId": request.deliveryAttemptId, "offerDigest": request.offerDigest,
        "journalDigest": request.journalDigest, "state": "acknowledged", "acceptedAt": 100,
    ], options: [.sortedKeys])
}

private func workerStartReceipt(for bytes: Data) throws -> Data {
    let request = try decodeOperationStartRequestV1(bytes)
    return try JSONSerialization.data(withJSONObject: [
        "schemaId": OperationSchemaIDsV1.operation_start_receipt,
        "protocolVersion": 1, "operationId": request.operationId,
        "deliveryAttemptId": request.deliveryAttemptId, "offerDigest": request.offerDigest,
        "state": "running", "policyIdentity": [
            "effectiveRevision": request.policyIdentity.effectiveRevision,
            "authenticatedEnvelopeDigest": request.policyIdentity.authenticatedEnvelopeDigest,
        ], "acceptedAt": 100,
    ], options: [.sortedKeys])
}

private func fixtureOffer() throws -> OperationOfferV1 {
    try buildOperationOfferV1(OperationOfferDraftV1(
        operationId: "10000000-0000-4000-8000-000000000601",
        deliveryAttemptId: "20000000-0000-4000-8000-000000000601",
        requestDigest: workerDigestText(0x10),
        targetBinding: TargetBindingV1(
            endpointId: "30000000-0000-4000-8000-000000000601",
            deviceKeyId: "40000000-0000-4000-8000-000000000601",
            deviceKeyFingerprint: workerDigestText(0x20), authorityVersion: 1
        ),
        operation: .install,
        target: HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/git"),
        policyIdentity: PolicyIdentityV1(
            effectiveRevision: 7, authenticatedEnvelopeDigest: workerDigestText(0x30)
        ),
        offeredAt: 100, leaseExpiresAt: 101
    ))
}

private func workerCommandOffer() throws -> CommandOfferV1 {
    try buildCommandOfferV1(CommandOfferDraftV1(
        operationId: "10000000-0000-4000-8000-000000000701",
        deliveryAttemptId: "20000000-0000-4000-8000-000000000701",
        requestDigest: workerDigestText(0x10),
        targetBinding: TargetBindingV1(
            endpointId: "30000000-0000-4000-8000-000000000701",
            deviceKeyId: "40000000-0000-4000-8000-000000000701",
            deviceKeyFingerprint: workerDigestText(0x20), authorityVersion: 1
        ), subcommand: "doctor", mutating: false, target: nil, flags: [],
        policyIdentity: PolicyIdentityV1(
            effectiveRevision: 7, authenticatedEnvelopeDigest: workerDigestText(0x30)
        ), offeredAt: 100, leaseExpiresAt: 101
    ))
}

private func workerDigestText(_ byte: UInt8) -> String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(repeating: byte, count: Int(CommandLimitsV1.digestBytes))
    )
}
