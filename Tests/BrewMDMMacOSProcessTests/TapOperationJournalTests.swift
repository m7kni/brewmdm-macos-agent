import BrewMDMProtocol
import BrewMDMPolicy
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMMacOSProcess

@Suite("authenticated tap operation journal")
struct TapOperationJournalTests {
    @Test("the copied cross-side fixture retains Lane K's exact hash")
    func copiedFixtureHashIsFrozen() throws {
        // Catches an endpoint fixture copy that silently diverges from the
        // server's frozen canonical trace.
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/tap-attempt-trace.v1.json")
        let bytes = try Data(contentsOf: url)
        #expect(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            == "d3f8e786ece3ee95cc10ea67adef84396f651ec977d3857ed8917eaecf4ff44a")
    }

    @Test("worker produces the frozen successful fixture request bytes")
    func successfulFixtureRequestsAreByteExact() async throws {
        // Catches any local JSON re-encoding, custody drift, timestamp drift,
        // or containment binding drift that would split the frozen wire seam.
        let trace = try FixtureTrace.successful()
        let offer = try decodeTapOperationOfferV1(trace.offer)
        let store = CrashTapJournalStore(crashAfter: nil)
        let sent = FixtureTransport(trace: trace)
        let clock = FixtureClock([1786651202, 1786651205, 1786651212])
        let client = HomebrewRemoteOperationClient(ports: sent.ports(), now: { clock.next() }, wait: { _ in })
        let preState = try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            try jsonString(trace.startRequest, key: "preStateDigest"), expectedByteCount: 32
        )
        let worker = TapOperationJournalWorker(
            journal: TapOperationJournal(store: store), client: client,
            containment: FixtureContainment(report: trace.containmentReport, preState: preState),
            now: { clock.next() }
        )
        #expect(try await worker.runThrowing(offer, exactOfferBytes: trace.offer))
        #expect(sent.acknowledgements == [trace.acknowledgementRequest])
        #expect(sent.starts == [trace.startRequest])
        #expect(sent.results == [trace.resultRequest])
    }

    @Test("worker produces the frozen prelaunch and post-start failure bytes")
    func failureFixtureRequestsAreByteExact() async throws {
        // Catches either authoritative error path serialising a different
        // terminal request than the frozen cross-side fixture.
        for trace in try FixtureFailureTrace.all() {
            let offer = try decodeTapOperationOfferV1(trace.offer)
            let store = CrashTapJournalStore(crashAfter: nil)
            let transport = try FixtureFailureTransport(trace: trace)
            let clock = FixtureClock(trace.postStart ? [1786651402, 1786651405, trace.failedAt] : [trace.failedAt])
            let worker = TapOperationJournalWorker(
                journal: TapOperationJournal(store: store),
                client: HomebrewRemoteOperationClient(ports: transport.ports(), now: { clock.next() }, wait: { _ in }),
                containment: try FixtureFailureContainment(trace: trace), now: { clock.next() }
            )
            let custody = try TapOperationJournalRecord(state: .offerReceived, offer: trace.offer).custodyDigest
            let expectedCustody = try jsonString(trace.failureRequest, key: "journalDigest")
            #expect(custody == expectedCustody, "actual custody: \(custody)")
            #expect(try await worker.runThrowing(offer, exactOfferBytes: trace.offer))
            let sent = try #require(
                transport.failures.first,
                "postStart=\(trace.postStart), acknowledgementCount=\(transport.acknowledgements.count), startCount=\(transport.starts.count)"
            )
            let actual = try JSONSerialization.jsonObject(with: sent) as! [String: Any]
            let expected = try JSONSerialization.jsonObject(with: trace.failureRequest) as! [String: Any]
            #expect(NSDictionary(dictionary: actual).isEqual(to: expected))
        }
    }

    @Test("fixture server refuses custody, order, plan, pre-state, and route-state mutations")
    func fixtureServerRefusesContractMutations() throws {
        // Catches restoring the old echo fake: every server-side binding used
        // by the cross-side trace must reject a one-coordinate mutation.
        let trace = try FixtureTrace.successful()
        let wrongCustody = try replacing(trace.startRequest, key: "journalDigest", value: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        let wrongPreState = try replacing(trace.startRequest, key: "preStateDigest", value: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        let wrongPlan = try replacing(trace.containmentReport, key: "planDigest", value: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")

        let replay = try FixtureTapServer(trace: trace)
        #expect(try replay.acknowledge(trace.acknowledgementRequest) == trace.acknowledgementReceipt)
        #expect(try replay.acknowledge(trace.acknowledgementRequest) == trace.acknowledgementReceipt)
        let unequalReplay = try replacing(trace.acknowledgementRequest, key: "journalDigest", value: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        #expect(throws: FixtureServerError.conflict) { try replay.acknowledge(unequalReplay) }

        let order = try FixtureTapServer(trace: trace)
        #expect(throws: FixtureServerError.conflict) { try order.start(trace.startRequest) }

        let custody = try FixtureTapServer(trace: trace)
        _ = try custody.acknowledge(trace.acknowledgementRequest)
        #expect(throws: FixtureServerError.conflict) { try custody.start(wrongCustody) }

        let preState = try FixtureTapServer(trace: trace)
        _ = try preState.acknowledge(trace.acknowledgementRequest)
        #expect(throws: FixtureServerError.conflict) { try preState.start(wrongPreState) }

        let plan = try FixtureTapServer(trace: trace)
        _ = try plan.acknowledge(trace.acknowledgementRequest)
        _ = try plan.start(trace.startRequest)
        #expect(throws: FixtureServerError.conflict) { try plan.validateContainmentReport(wrongPlan) }

        let route = try FixtureTapServer(trace: trace)
        #expect(throws: FixtureServerError.conflict) { try route.result(trace.resultRequest) }
    }

    @Test("restart matrix preserves one live launch and never relaunches after intent")
    func restartMatrixUsesRealWorkerAndContainmentCounter() async throws {
        // Catches recovery that calls the containment coordinator after the
        // launch-intent fsync, causing a second Homebrew mutation.
        for crashState in TapOperationJournalState.allCases {
            let fixture = try TapWorkerFixture(crashAfter: crashState)
            if crashState == .failurePending {
                try fixture.seedFailurePending()
            } else {
                _ = try? await fixture.worker.runThrowing(
                    fixture.offer, exactOfferBytes: fixture.offerBytes
                )
            }
            let beforeRecovery = await fixture.containment.launchCount
            #expect(try await fixture.restartedWorker.drainThrowing())
            let afterRecovery = await fixture.containment.launchCount
            switch crashState {
            case .offerReceived, .acknowledgementPending, .acknowledged, .startPending, .startAuthorized:
                #expect(afterRecovery == 1, "\(crashState)")
            case .launchIntent, .executed, .resultPending, .failurePending, .completed:
                #expect(afterRecovery == beforeRecovery, "\(crashState)")
            }
            #expect(afterRecovery <= 1, "\(crashState)")
        }
    }

    @Test("same-attempt replay preserves the exact offer and custody digest")
    func sameAttemptReplayPreservesExactOfferCustody() throws {
        let template = try decodeTapOperationOfferV1(FixtureTrace.successful().offer)
        func offerBytes(for remote: String) throws -> Data {
            let offer = try buildTapOperationOfferV1(.init(
                operationId: template.operationId,
                deliveryAttemptId: template.deliveryAttemptId,
                requestDigest: template.requestDigest,
                targetBinding: template.targetBinding,
                tap: .init(name: template.tap.name, gitRemoteURL: remote),
                policyIdentity: template.policyIdentity,
                offeredAt: template.offeredAt,
                leaseExpiresAt: template.leaseExpiresAt
            ))
            return try JSONEncoder().encode(offer)
        }

        let original = try offerBytes(for: "https://first.example/homebrew-tools")
        let differentOrigin = try offerBytes(for: "https://second.example/homebrew-tools")
        let differentEncoding = original + Data("\n".utf8)
        let offer = try decodeTapOperationOfferV1(original)
        let alternate = try decodeTapOperationOfferV1(differentOrigin)
        try #require(offer.operationId == alternate.operationId)
        try #require(offer.deliveryAttemptId == alternate.deliveryAttemptId)
        try #require(offer.tap.gitRemoteURL != alternate.tap.gitRemoteURL)
        try #require(try decodeTapOperationOfferV1(differentEncoding) == offer)

        let directory = FileManager.default.temporaryDirectory
            .appending(path: "brewmdm-tap-custody-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = TapOperationJournal(store: DarwinTapOperationJournal(testDirectory: directory.path))
        let received = try journal.receive(original)
        #expect(received.state == .offerReceived)
        #expect(received.offer == original)

        // Recover before replay can recreate a missing record.
        let reopened = TapOperationJournal(store: DarwinTapOperationJournal(testDirectory: directory.path))
        let recovered = try #require(try reopened.recover())
        #expect(recovered == received)
        #expect(recovered.offer == original)
        #expect(recovered.custodyDigest == received.custodyDigest)
        #expect(try reopened.receive(original) == received)
        for replay in [differentOrigin, differentEncoding] {
            #expect(throws: TapOperationJournalError.conflict) { try reopened.receive(replay) }
            let retained = try #require(try reopened.recover())
            #expect(retained == received) // Includes the original bytes and custody digest.
        }
    }

    @Test("the worker stores exact ingress offer and exact result receipt bytes")
    func custodyAndReceiptBytesAreExact() async throws {
        // Catches re-encoding a transport offer or terminal receipt instead of
        // preserving the authenticated bytes required for replay.
        let fixture = try TapWorkerFixture(crashAfter: nil)
        _ = try decodeHomebrewContainmentReportV1(
            try await fixture.containment.reserveUnknownReport(for: fixture.offer)
        )
        #expect(try await fixture.worker.runThrowing(fixture.offer, exactOfferBytes: fixture.offerBytes))
        let record = try #require(try fixture.store.read())
        #expect(record.offer == fixture.offerBytes)
        #expect(record.resultReceipt == fixture.transport.resultReceiptBytes)
    }

    @Test("every network and launch boundary follows the durable fsync sequence")
    func fsyncOrderingIsObserved() async throws {
        // Catches an acknowledgement, start, result, or mutation launch before
        // file and directory fsync make its predecessor recoverable.
        let fixture = try TapWorkerFixture(crashAfter: nil)
        #expect(try await fixture.worker.runThrowing(
            fixture.offer, exactOfferBytes: fixture.offerBytes
        ))
        #expect(await fixture.store.boundariesFollowDurableWrites)

        let events = fixture.recorder.events
        func assertImmediatelyPreceded(
            _ boundary: TapAttemptBoundary, by state: TapOperationJournalState
        ) {
            let boundaryIndex = events.firstIndex {
                $0.boundary == boundary && $0.phase == .will
            }
            #expect(boundaryIndex != nil, "missing \(boundary.rawValue).will")
            guard let boundaryIndex,
                  let expectedSequence = fixture.store.directoryFsyncSequence(for: state)
            else { return }
            let durablePredecessor = events[..<boundaryIndex].last {
                $0.boundary == .journalDirectoryFsync && $0.phase == .did
            }
            #expect(
                durablePredecessor?.sequence == expectedSequence,
                "\(boundary.rawValue) must follow the \(state.rawValue) directory fsync"
            )
        }

        assertImmediatelyPreceded(.networkAck, by: .acknowledgementPending)
        assertImmediatelyPreceded(.networkStart, by: .startPending)
        assertImmediatelyPreceded(.mutationLaunch, by: .launchIntent)
        assertImmediatelyPreceded(.networkResult, by: .resultPending)
    }

    @Test("changed pre-state records a no-launch containment result")
    func changedPreStateNeverLaunches() async throws {
        // Catches a worker that treats a changed pre-state as permission to
        // cross the irreversible mutation boundary after start acceptance.
        let fixture = try TapWorkerFixture(crashAfter: nil)
        await fixture.containment.mismatchAfterStart()
        #expect(try await fixture.worker.runThrowing(fixture.offer, exactOfferBytes: fixture.offerBytes))
        #expect(await fixture.containment.launchCount == 0)
        #expect(
            try decodeOperationResultReceiptV1(fixture.transport.resultReceiptBytes).targetState == "failed"
        )
    }

    @Test("changed pre-state replays one durable no-launch result across restart points")
    func changedPreStateRestartReplayNeverLaunches() async throws {
        // Catches recovery that loses the no-launch result or converts a
        // pre-state refusal into new mutation authority after a crash.
        for state in [.startAuthorized, .executed, .resultPending, .completed] as [TapOperationJournalState] {
            let fixture = try TapWorkerFixture(crashAfter: state)
            await fixture.containment.mismatchAfterStart()
            _ = try? await fixture.worker.runThrowing(
                fixture.offer, exactOfferBytes: fixture.offerBytes
            )
            let durableBeforeRestart = try fixture.store.read()?.result
            #expect(try await fixture.restartedWorker.drainThrowing())
            let record = try #require(try fixture.store.read())
            if let durableBeforeRestart {
                #expect(record.result == durableBeforeRestart, "\(state)")
            }
            #expect(fixture.transport.resultRequests.allSatisfy { $0 == record.result }, "\(state)")
            #expect(await fixture.containment.launchCount == 0, "\(state)")
        }
    }

    @Test("a crash after latch clearance replays the durable result without relaunch")
    func postClearanceRestartReplaysResult() async throws {
        // Catches result construction after latch clearance, which loses the
        // only replay authority when the process crashes at that boundary.
        let fixture = try TapWorkerFixture(crashAfter: nil)
        await fixture.containment.crashAfterFirstDelivery()
        _ = try? await fixture.worker.runThrowing(
            fixture.offer, exactOfferBytes: fixture.offerBytes
        )
        let durableResult = try #require(try fixture.store.read()?.result)
        #expect(try await fixture.restartedWorker.drainThrowing())
        #expect(await fixture.containment.launchCount == 1)
        #expect(await fixture.containment.deliveryCount == 2)
        #expect(fixture.transport.resultRequests == [durableResult])
    }

    @Test("terminal receipt retires the journal after durable completion")
    func terminalReceiptRetiresJournal() async throws {
        // Catches successor polling seeing a completed journal because the
        // terminal receipt was stored without directory-fsynced retirement.
        let fixture = try TapWorkerFixture(crashAfter: nil)
        #expect(try await fixture.worker.runThrowing(
            fixture.offer, exactOfferBytes: fixture.offerBytes
        ))
        #expect(await fixture.store.didRetire)
    }

    @Test("one injected recorder observes real tap side effects in order")
    func recorderObservesRealBoundaries() async throws {
        // Catches a test-only event sequence that is disconnected from the
        // client and containment side effects exercised by the worker.
        let fixture = try TapWorkerFixture(crashAfter: nil)
        #expect(try await fixture.worker.runThrowing(
            fixture.offer, exactOfferBytes: fixture.offerBytes
        ))
        let events = fixture.recorder.events
        #expect(events.contains { $0.boundary == .networkAck && $0.phase == .will })
        #expect(events.contains { $0.boundary == .networkStart && $0.phase == .did })
        #expect(events.contains { $0.boundary == .mutationLaunch && $0.phase == .will })
        #expect(events.contains { $0.boundary == .networkResult && $0.phase == .did })
        #expect(events.enumerated().allSatisfy { $0.element.sequence == UInt64($0.offset + 1) })
    }

    @Test("every recorder occurrence restarts without a second mutation launch")
    func recorderCrashMatrixPreservesAtMostOneLaunch() async throws {
        // Catches recovery that rebuilds launch authority after a crash at a
        // real persistence, network, containment, or launch boundary.
        let baseline = try TapWorkerFixture(crashAfter: nil)
        #expect(try await baseline.worker.runThrowing(
            baseline.offer, exactOfferBytes: baseline.offerBytes
        ))
        let baselineEvents = baseline.recorder.events
        let repeatedDirectoryFsyncs = baselineEvents.filter {
            $0.boundary == .journalDirectoryFsync && $0.phase == .did
        }
        #expect(repeatedDirectoryFsyncs.count > 1, "baseline must include repeated durable hooks")

        var injectedSequences = Set<UInt64>()
        for event in baselineEvents {
            let fixture = try TapWorkerFixture(
                crashAfter: nil, crashAtSequence: event.sequence
            )
            _ = try? await fixture.worker.runThrowing(
                fixture.offer, exactOfferBytes: fixture.offerBytes
            )
            #expect(
                fixture.recorder.interruptedSequence == event.sequence,
                "sequence \(event.sequence) \(event.boundary.rawValue).\(event.phase.rawValue)"
            )
            injectedSequences.insert(event.sequence)
            #expect(try await fixture.restartedWorker.drainThrowing(), "sequence \(event.sequence)")
            #expect(await fixture.containment.launchCount <= 1, "sequence \(event.sequence)")
        }
        #expect(injectedSequences == Set(baselineEvents.map(\.sequence)))
        #expect(repeatedDirectoryFsyncs.allSatisfy { injectedSequences.contains($0.sequence) })
    }

    @Test("production assembly crashes every recorder occurrence with state-specific durability")
    func productionAssemblyCrashMatrixCoversEveryRecorderOccurrence() async throws {
        let baseline = try await ProductionTapJournalMatrixFixture(crashAtSequence: nil)
        #expect(try await baseline.makeWorker().runThrowing(
            baseline.offer, exactOfferBytes: baseline.offerBytes
        ))
        #expect(baseline.makeTapWorkerCalls == 1)

        let events = baseline.recorder.events
        let repeatedDirectoryFsyncs = events.filter {
            $0.boundary == .journalDirectoryFsync && $0.phase == .did
        }
        #expect(repeatedDirectoryFsyncs.count > 1)

        func assertImmediatelyPreceded(
            _ boundary: TapAttemptBoundary, by state: TapOperationJournalState
        ) {
            guard let boundaryIndex = events.firstIndex(where: {
                $0.boundary == boundary && $0.phase == .will
            }), let expected = baseline.store.directoryFsyncSequence(for: state)
            else {
                Issue.record("missing production \(boundary.rawValue) or \(state.rawValue) fsync")
                return
            }
            let predecessor = events[..<boundaryIndex].last {
                $0.boundary == .journalDirectoryFsync && $0.phase == .did
            }
            #expect(predecessor?.sequence == expected)
        }
        assertImmediatelyPreceded(.networkAck, by: .acknowledgementPending)
        assertImmediatelyPreceded(.networkStart, by: .startPending)
        assertImmediatelyPreceded(.mutationLaunch, by: .launchIntent)
        assertImmediatelyPreceded(.networkResult, by: .resultPending)

        var injected = Set<UInt64>()
        for event in events {
            let fixture = try await ProductionTapJournalMatrixFixture(
                crashAtSequence: event.sequence
            )
            _ = try? await fixture.makeWorker().runThrowing(
                fixture.offer, exactOfferBytes: fixture.offerBytes
            )
            #expect(fixture.recorder.interruptedSequence == event.sequence)
            injected.insert(event.sequence)
            #expect(try await fixture.makeWorker().drainThrowing(), "sequence \(event.sequence)")
            #expect(await fixture.launcher.count <= 1, "sequence \(event.sequence)")
            #expect(fixture.transport.allAcceptedResultsBindRegisteredReports)
        }
        #expect(injected == Set(events.map(\.sequence)))
        #expect(repeatedDirectoryFsyncs.allSatisfy { injected.contains($0.sequence) })

        let launchIntentFsync = try #require(
            baseline.store.directoryFsyncSequence(for: .launchIntent)
        )
        let unknownRecovery = try await ProductionTapJournalMatrixFixture(
            crashAtSequence: launchIntentFsync
        )
        _ = try? await unknownRecovery.makeWorker().runThrowing(
            unknownRecovery.offer, exactOfferBytes: unknownRecovery.offerBytes
        )
        #expect(try await unknownRecovery.makeWorker().drainThrowing())
        #expect(await unknownRecovery.launcher.count == 0)
        #expect(unknownRecovery.transport.resultTargetStates == ["failed"])
    }

    @Test("failure transport recorder crashes replay the exact durable request")
    func failureRecorderCrashReplayIsExact() async throws {
        // Catches a crash during terminal failure delivery rebuilding a request
        // with a different custody digest or permitting a mutation launch.
        for phase in [TapAttemptBoundaryPhase.will, .did] {
            let fixture = try TapWorkerFixture(crashAfter: nil, crashAt: (.networkFailure, phase))
            try fixture.seedFailurePending()
            _ = try? await fixture.worker.drainThrowing()
            #expect(try await fixture.restartedWorker.drainThrowing())
            #expect(await fixture.containment.launchCount == 0)
        }
    }

    @Test("the production worker assembly refuses a tap offer without acknowledging or running anything")
    func productionWorkerRefusesTapOffer() async throws {
        // Catches a composition that wires a tap worker again: a real tap worker
        // acknowledges the offer to the server before it reaches containment.
        let trace = try FixtureTrace.successful()
        let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-tap-refusal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard chmod(directory.path, S_IRWXU) == 0 else { throw TapTestError.simulatedCrash }
        let calls = ProductionWorkerCalls()
        let client = HomebrewRemoteOperationClient(
            ports: .init(
                receiveOffer: { await calls.record("receive"); return trace.offer },
                acknowledge: { _ in await calls.record("acknowledge"); return Data() },
                start: { _ in await calls.record("start"); return Data() },
                outputChunk: { _ in await calls.record("output"); return Data() },
                result: { _ in await calls.record("result"); return Data() },
                failure: { _ in await calls.record("failure"); return Data() }
            ),
            now: { 1786651202 }, wait: { _ in }
        )
        let committer = HomebrewRemoteOperationJournalCommitter(
            journal: DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path),
            client: client, now: { 1786651202 }
        )
        let worker = HomebrewRemoteOperationComposition.makeWorker(
            client: client,
            committer: committer,
            runner: ProductionWorkerRecordingRunner(calls: calls),
            command: HomebrewRemoteCommandAssembly(
                worker: ProductionWorkerIdleCommandWorker(),
                telemetryReporter: { _ in }
            ),
            policyConvergenceRefresher: ProductionWorkerIdlePolicyRefresher()
        )

        #expect(await worker.runCycle()
            == .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds))
        #expect(await calls.values == ["receive"])
    }
}

private actor ProductionWorkerCalls {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

private struct ProductionWorkerRecordingRunner: HomebrewRemoteOperationWorkerRunning {
    let calls: ProductionWorkerCalls
    func run(
        _: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        await calls.record("run")
        return .terminalReplay
    }
}

private struct ProductionWorkerIdleCommandWorker: HomebrewRemoteCommandWorkerRunning {
    func drain() async -> Bool { true }
    func run(_: CommandOfferV1) async -> Bool { false }
}

private struct ProductionWorkerIdlePolicyRefresher: HomebrewRemotePolicyConvergenceRefreshing {
    func refresh() async {}
}

private final class TapWorkerFixture: @unchecked Sendable {
    let store: CrashTapJournalStore
    let containment: CountingContainment
    let transport: TapTransport
    let recorder: RecordingTapAttemptEventRecorder
    let offer: TapOperationOfferV1
    let offerBytes: Data
    let worker: TapOperationJournalWorker
    let restartedWorker: TapOperationJournalWorker

    init(
        crashAfter: TapOperationJournalState?,
        crashAt: (TapAttemptBoundary, TapAttemptBoundaryPhase)? = nil,
        crashAtSequence: UInt64? = nil
    ) throws {
        recorder = RecordingTapAttemptEventRecorder(
            crashAt: crashAt, crashAtSequence: crashAtSequence
        )
        store = CrashTapJournalStore(crashAfter: crashAfter)
        transport = TapTransport()
        containment = CountingContainment(terminalTransport: transport)
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x11, count: 32))
        offer = try buildTapOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            requestDigest: digest,
            targetBinding: .init(endpointId: "30000000-0000-4000-8000-000000000001", deviceKeyId: "40000000-0000-4000-8000-000000000001", deviceKeyFingerprint: digest, authorityVersion: 1),
            tap: .init(name: "acme/tools", gitRemoteURL: "https://github.com/acme/homebrew-tools"),
            policyIdentity: .init(effectiveRevision: 1, authenticatedEnvelopeDigest: digest),
            offeredAt: 1, leaseExpiresAt: 100
        ))
        offerBytes = try JSONEncoder().encode(offer)
        let client = HomebrewRemoteOperationClient(ports: transport.ports(), now: { 2 }, wait: { _ in })
        worker = TapOperationJournalWorker(
            journal: TapOperationJournal(store: store, recorder: recorder), client: client,
            containment: containment, now: { 2 }, recorder: recorder
        )
        restartedWorker = TapOperationJournalWorker(
            journal: TapOperationJournal(store: store, recorder: recorder), client: client,
            containment: containment, now: { 2 }, recorder: recorder
        )
    }

    func seedFailurePending() throws {
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x55, count: 32))
        let request = Data(#"{"schemaId":"urn:brewmdm:protocol:operation-failure-request:v1","protocolVersion":1,"operationId":"10000000-0000-4000-8000-000000000001","deliveryAttemptId":"20000000-0000-4000-8000-000000000001","offerDigest":"\#(offer.offerDigest)","journalDigest":"\#(digest)","stage":"prelaunch","failureReason":"policy-changed","failedAt":2}"#.utf8)
        try store.seed(try TapOperationJournalRecord(state: .failurePending, offer: offerBytes, failure: request))
    }
}

private enum TapTestError: Error { case simulatedCrash }

private struct FixtureTrace {
    let offer, acknowledgementRequest, acknowledgementReceipt, startRequest, startReceipt, resultRequest, resultReceipt, containmentReport: Data
    static func successful() throws -> Self {
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/tap-attempt-trace.v1.json")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let trace = root["successfulAttempt"] as! [String: Any]
        func value(_ key: String) -> Data { Data((trace[key] as! String).utf8) }
        return .init(offer: value("offer"), acknowledgementRequest: value("acknowledgementRequest"), acknowledgementReceipt: value("acknowledgementReceipt"), startRequest: value("startRequest"), startReceipt: value("startReceipt"), resultRequest: value("resultRequest"), resultReceipt: value("resultReceipt"), containmentReport: value("containmentReport"))
    }
}

private struct FixtureFailureTrace {
    let offer, failureRequest, failureReceipt: Data
    let acknowledgementReceipt, startRequest, startReceipt: Data?
    let failedAt: UInt64
    let postStart: Bool
    static func all() throws -> [Self] {
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/tap-attempt-trace.v1.json")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        func make(_ key: String, post: Bool) -> Self {
            let value = root[key] as! [String: Any]
            let bytes: (String) -> Data = { Data((value[$0] as! String).utf8) }
            let request = bytes("failureRequest")
            let time = ((try? JSONSerialization.jsonObject(with: request) as? [String: Any])?["failedAt"] as? NSNumber)?.uint64Value ?? 0
            return .init(offer: bytes("offer"), failureRequest: request, failureReceipt: bytes("failureReceipt"), acknowledgementReceipt: (value["acknowledgementReceipt"] as? String).map { Data($0.utf8) }, startRequest: (value["startRequest"] as? String).map { Data($0.utf8) }, startReceipt: (value["startReceipt"] as? String).map { Data($0.utf8) }, failedAt: time, postStart: post)
        }
        return [make("prelaunchFailureAttempt", post: false), make("postStartFailureAttempt", post: true)]
    }
}

private final class FixtureFailureTransport: @unchecked Sendable {
    private enum State { case offered, acknowledged, started, completed }
    let trace: FixtureFailureTrace; private let lock = NSLock(); private(set) var acknowledgements: [Data] = []; private(set) var starts: [Data] = []; private(set) var failures: [Data] = []
    private let offer: TapOperationOfferV1; private let custody: String; private var state: State = .offered; private var failure: Data?
    init(trace: FixtureFailureTrace) throws {
        self.trace = trace
        offer = try decodeTapOperationOfferV1(trace.offer)
        custody = try jsonString(trace.failureRequest, key: "journalDigest")
    }
    func ports() -> HomebrewRemoteOperationHTTPPorts {
        .init(receiveOffer: { nil }, acknowledge: { try self.acknowledge($0) },
              start: { try self.start($0) }, outputChunk: { _ in Data() },
              result: { _ in Data() }, failure: { try self.fail($0) })
    }

    private func acknowledge(_ bytes: Data) throws -> Data { try lock.withLock {
        acknowledgements.append(bytes)
        let request = try decodeOperationAcknowledgementRequestV1(bytes)
        try validate(request.operationId, request.deliveryAttemptId, request.offerDigest, request.journalDigest)
        guard trace.postStart, state == .offered else { throw FixtureServerError.conflict }
        state = .acknowledged
        return trace.acknowledgementReceipt!
    } }

    private func start(_ bytes: Data) throws -> Data { try lock.withLock {
        starts.append(bytes)
        let request = try decodeOperationStartRequestV1(bytes)
        try validate(request.operationId, request.deliveryAttemptId, request.offerDigest, request.journalDigest)
        let expectedPreState = try jsonString(trace.startRequest!, key: "preStateDigest")
        guard state == .acknowledged, request.preStateDigest == expectedPreState else { throw FixtureServerError.conflict }
        state = .started
        return trace.startReceipt!
    } }

    private func fail(_ bytes: Data) throws -> Data { try lock.withLock {
        failures.append(bytes)
        let request = try decodeOperationFailureRequestV1(bytes)
        try validate(request.operationId, request.deliveryAttemptId, request.offerDigest, request.journalDigest)
        let expectedState: State = trace.postStart ? .started : .offered
        if state == .completed, bytes == failure { return trace.failureReceipt }
        guard state == expectedState else { throw FixtureServerError.conflict }
        failure = bytes; state = .completed
        return trace.failureReceipt
    } }

    private func validate(_ operationID: String, _ attemptID: String, _ offerDigest: String, _ requestCustody: String) throws {
        guard operationID == offer.operationId, attemptID == offer.deliveryAttemptId,
              offerDigest == offer.offerDigest, requestCustody == custody
        else { throw FixtureServerError.conflict }
    }
}

private actor FixtureFailureContainment: TapOperationContainmentCoordinating {
    let postStart: Bool; let preState: Data
    init(trace: FixtureFailureTrace) throws {
        postStart = trace.postStart
        preState = try trace.postStart ? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(try jsonString(trace.startRequest ?? Data(), key: "preStateDigest"), expectedByteCount: 32) : Data()
    }
    func prepare(_: TapOperationOfferV1) async throws -> Data { if !postStart { throw TapTestError.simulatedCrash }; return preState }
    func reserveUnknownReport(for _: TapOperationOfferV1) async throws -> Data { throw TapTestError.simulatedCrash }
    func preStateChangedReport(for _: TapOperationOfferV1, savedPreState _: Data, fixedPlanBytes _: Data) async throws -> Data { throw TapTestError.simulatedCrash }
    func launch(_: TapOperationOfferV1, acceptedStartPreState _: Data, fixedPlanBytes _: Data) async throws -> Data { throw TapTestError.simulatedCrash }
    func recover(_: TapOperationOfferV1, reservedUnknownReport: Data) async throws -> Data { reservedUnknownReport }
    func deliver(_: Data, offer _: TapOperationOfferV1) async throws {}
}

private func jsonString(_ bytes: Data, key: String) throws -> String {
    guard let value = (try JSONSerialization.jsonObject(with: bytes) as? [String: Any])?[key] as? String else { throw TapTestError.simulatedCrash }
    return value
}

private func replacing(_ bytes: Data, key: String, value: String) throws -> Data {
    var object = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
    object[key] = value
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
}

private final class FixtureClock: @unchecked Sendable {
    private let lock = NSLock(); private var values: [UInt64]
    init(_ values: [UInt64]) { self.values = values }
    func next() -> UInt64 { lock.withLock { values.isEmpty ? 0 : values.removeFirst() } }
}

private final class FixtureTransport: @unchecked Sendable {
    let server: FixtureTapServer
    private(set) var acknowledgements: [Data] = []; private(set) var starts: [Data] = []; private(set) var results: [Data] = []
    init(trace: FixtureTrace) { server = try! FixtureTapServer(trace: trace) }
    func ports() -> HomebrewRemoteOperationHTTPPorts {
        .init(receiveOffer: { nil }, acknowledge: { [self] bytes in acknowledgements.append(bytes); return try server.acknowledge(bytes) }, start: { [self] bytes in starts.append(bytes); return try server.start(bytes) }, outputChunk: { _ in Data() }, result: { [self] bytes in results.append(bytes); return try server.result(bytes) })
    }
}

private enum FixtureServerError: Error, Equatable { case conflict }

// This deliberately models the frozen server transitions rather than echoing
// the request digest. It is the endpoint's executable contract boundary.
private final class FixtureTapServer: @unchecked Sendable {
    private enum State { case offered, acknowledged, started, completed }
    private let offer: TapOperationOfferV1
    private let custodyDigest: String
    private let acknowledgementReceipt, startReceipt, resultReceipt: Data
    private let expectedPreState, expectedPlanDigest, containmentReport: String
    private var state: State = .offered
    private var acknowledgementRequest, startRequest, resultRequest: Data?

    init(trace: FixtureTrace) throws {
        offer = try decodeTapOperationOfferV1(trace.offer)
        custodyDigest = try jsonString(trace.acknowledgementRequest, key: "journalDigest")
        acknowledgementReceipt = trace.acknowledgementReceipt
        startReceipt = trace.startReceipt
        resultReceipt = trace.resultReceipt
        expectedPreState = try jsonString(trace.startRequest, key: "preStateDigest")
        expectedPlanDigest = try jsonString(trace.containmentReport, key: "planDigest")
        containmentReport = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try canonicalHomebrewContainmentReportDigest(try decodeHomebrewContainmentReportV1(trace.containmentReport))
        )
    }

    func acknowledge(_ bytes: Data) throws -> Data {
        let request = try decodeOperationAcknowledgementRequestV1(bytes)
        try validate(request.operationId, request.deliveryAttemptId, request.offerDigest, request.journalDigest)
        if state == .acknowledged, bytes == acknowledgementRequest { return acknowledgementReceipt }
        guard state == .offered else { throw FixtureServerError.conflict }
        acknowledgementRequest = bytes; state = .acknowledged
        return acknowledgementReceipt
    }

    func start(_ bytes: Data) throws -> Data {
        let request = try decodeOperationStartRequestV1(bytes)
        try validate(request.operationId, request.deliveryAttemptId, request.offerDigest, request.journalDigest)
        guard request.preStateDigest == expectedPreState else { throw FixtureServerError.conflict }
        if state == .started, bytes == startRequest { return startReceipt }
        guard state == .acknowledged else { throw FixtureServerError.conflict }
        startRequest = bytes; state = .started
        return startReceipt
    }

    func result(_ bytes: Data) throws -> Data {
        let request = try decodeOperationResultV1(bytes)
        try validate(request.operationId, request.deliveryAttemptId, request.offerDigest, request.journalDigest)
        guard request.containmentReportDigest == containmentReport else { throw FixtureServerError.conflict }
        if state == .completed, bytes == resultRequest { return resultReceipt }
        guard state == .started else { throw FixtureServerError.conflict }
        resultRequest = bytes; state = .completed
        return resultReceipt
    }

    func validateContainmentReport(_ bytes: Data) throws {
        let report = try decodeHomebrewContainmentReportV1(bytes)
        guard report.planDigest == expectedPlanDigest else { throw FixtureServerError.conflict }
    }

    private func validate(_ operationID: String, _ attemptID: String, _ offerDigest: String, _ custody: String) throws {
        guard operationID == offer.operationId, attemptID == offer.deliveryAttemptId,
              offerDigest == offer.offerDigest, custody == custodyDigest
        else { throw FixtureServerError.conflict }
    }
}

private actor FixtureContainment: TapOperationContainmentCoordinating {
    let report: Data; let preState: Data
    init(report: Data, preState: Data) { self.report = report; self.preState = preState }
    func prepare(_: TapOperationOfferV1) async throws -> Data { preState }
    func reserveUnknownReport(for _: TapOperationOfferV1) async throws -> Data { report }
    func preStateChangedReport(for _: TapOperationOfferV1, savedPreState _: Data, fixedPlanBytes _: Data) async throws -> Data { report }
    func launch(_: TapOperationOfferV1, acceptedStartPreState _: Data, fixedPlanBytes _: Data) async throws -> Data { report }
    func recover(_: TapOperationOfferV1, reservedUnknownReport: Data) async throws -> Data { reservedUnknownReport }
    func deliver(_: Data, offer _: TapOperationOfferV1) async throws {}
}

private final class RecordingTapAttemptEventRecorder: TapAttemptEventRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var next: UInt64 = 0
    private var stored: [TapAttemptBoundaryEvent] = []
    private let crashAt: (TapAttemptBoundary, TapAttemptBoundaryPhase)?
    private let crashAtSequence: UInt64?
    private var crashed = false
    private(set) var interruptedSequence: UInt64?

    init(
        crashAt: (TapAttemptBoundary, TapAttemptBoundaryPhase)? = nil,
        crashAtSequence: UInt64? = nil
    ) {
        self.crashAt = crashAt
        self.crashAtSequence = crashAtSequence
    }
    func record(operationID: String, deliveryAttemptID: String, boundary: TapAttemptBoundary, phase: TapAttemptBoundaryPhase) throws {
        try lock.withLock {
            next += 1
            stored.append(.init(operationID: operationID, deliveryAttemptID: deliveryAttemptID,
                                sequence: next, boundary: boundary, phase: phase))
            if !crashed,
               crashAtSequence == next || (crashAt?.0 == boundary && crashAt?.1 == phase) {
                crashed = true
                interruptedSequence = next
                throw TapAttemptBoundaryInterruption.injected
            }
        }
    }
    var events: [TapAttemptBoundaryEvent] { lock.withLock { stored } }
}

private final class CrashTapJournalStore: TapOperationJournalPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private let crashAfter: TapOperationJournalState?
    private var crashed = false
    private var record: TapOperationJournalRecord?
    private var eventLog: [[String]] = []
    private var directoryFsyncSequences: [TapOperationJournalState: UInt64] = [:]
    private var retired = false

    init(crashAfter: TapOperationJournalState?) { self.crashAfter = crashAfter }
    func read() throws -> TapOperationJournalRecord? { lock.withLock { record } }
    func replaceDurably(_ value: TapOperationJournalRecord, recorder: any TapAttemptEventRecording) throws {
        try lock.withLock {
            let offer = try decodeTapOperationOfferV1(value.offer)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalWrite, phase: .will)
            record = value
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalWrite, phase: .did)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalFileFsync, phase: .will)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalFileFsync, phase: .did)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalRename, phase: .will)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalRename, phase: .did)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalDirectoryFsync, phase: .will)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalDirectoryFsync, phase: .did)
            if let recorder = recorder as? RecordingTapAttemptEventRecorder {
                directoryFsyncSequences[value.state] = recorder.events.last?.sequence
            }
            eventLog.append(["write", "file-fsync", "rename", "directory-fsync"])
            if !crashed, value.state == crashAfter {
                crashed = true
                throw TapTestError.simulatedCrash
            }
        }
    }
    func retireDurably(_ record: TapOperationJournalRecord, recorder: any TapAttemptEventRecording) throws { try lock.withLock {
        let offer = try decodeTapOperationOfferV1(record.offer)
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalRetire, phase: .will)
        retired = true
        eventLog.append(["retire", "directory-fsync"])
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalRetire, phase: .did)
    } }
    var didRetire: Bool { get async { lock.withLock { retired } } }
    func seed(_ value: TapOperationJournalRecord) throws { lock.withLock { record = value } }
    var boundariesFollowDurableWrites: Bool {
        get async { lock.withLock { eventLog.allSatisfy {
            $0 == ["write", "file-fsync", "rename", "directory-fsync"]
                || $0 == ["retire", "directory-fsync"]
        } } }
    }
    func directoryFsyncSequence(for state: TapOperationJournalState) -> UInt64? {
        lock.withLock { directoryFsyncSequences[state] }
    }
}

private actor CountingContainment: TapOperationContainmentCoordinating {
    private let terminalTransport: TapTransport
    private(set) var launchCount = 0
    private(set) var deliveryCount = 0
    private var prepareCount = 0
    private var mismatch = false
    private var crashAfterDelivery = false
    init(terminalTransport: TapTransport) { self.terminalTransport = terminalTransport }
    func mismatchAfterStart() { mismatch = true }
    func crashAfterFirstDelivery() { crashAfterDelivery = true }
    func prepare(_: TapOperationOfferV1) async throws -> Data {
        prepareCount += 1
        return Data(repeating: mismatch && prepareCount > 1 ? 0x77 : 0x66, count: 32)
    }
    func reserveUnknownReport(for offer: TapOperationOfferV1) async throws -> Data { try report(offer, outcome: .containmentUnknown) }
    func preStateChangedReport(for offer: TapOperationOfferV1, savedPreState: Data, fixedPlanBytes: Data) async throws -> Data {
        _ = savedPreState; _ = fixedPlanBytes
        return try report(offer, outcome: .preStateChanged)
    }
    func launch(
        _ offer: TapOperationOfferV1, acceptedStartPreState: Data, fixedPlanBytes _: Data
    ) async throws -> Data {
        if mismatch {
            return try report(
                offer, outcome: .preStateChanged, preState: acceptedStartPreState
            )
        }
        launchCount += 1
        return try report(offer, outcome: .executedContained)
    }
    func recover(_ offer: TapOperationOfferV1, reservedUnknownReport: Data) async throws -> Data { _ = offer; return reservedUnknownReport }
    func deliver(_: Data, offer _: TapOperationOfferV1) async throws {
        deliveryCount += 1
        if crashAfterDelivery, deliveryCount == 1 { throw TapTestError.simulatedCrash }
    }

    private func report(
        _ offer: TapOperationOfferV1, outcome: HomebrewContainmentOutcomeV1,
        preState: Data? = nil
    ) throws -> Data {
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x44, count: 32))
        let preStateDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(preState ?? Data(repeating: 0x44, count: 32))
        let planDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashHomebrewDependencyPlanV3(
                operation: .tapAdd, target: .init(kind: .tap, identity: offer.tap.name), references: []
            )
        )
        let report = HomebrewContainmentReportV1(
            executionId: offer.operationId, containmentOperation: .tapAdd,
            containmentTarget: .init(kind: .tap, identity: offer.tap.name),
            effectiveRevision: offer.policyIdentity.effectiveRevision,
            authenticatedEnvelopeDigest: offer.policyIdentity.authenticatedEnvelopeDigest,
            planDigest: planDigest, preStateDigest: preStateDigest, postStateDigest: outcome == .containmentUnknown ? nil : digest,
            outcome: outcome, unexpectedChanges: []
        )
        let bytes = try encodeHomebrewContainmentReportTransportV1(report)
        try terminalTransport.bindTerminalReport(bytes)
        return bytes
    }
}

private final class TapTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var storedResultReceiptBytes = Data()
    private var storedResultRequests: [Data] = []
    private var acceptedResultBindings: [(Data, HomebrewContainmentReportV1)] = []
    private var acceptedResultStates: [String] = []
    private var terminalReports: [String: HomebrewContainmentReportV1] = [:]
    var resultReceiptBytes: Data { lock.withLock { storedResultReceiptBytes } }
    var resultRequests: [Data] { lock.withLock { storedResultRequests } }
    var resultTargetStates: [String] { lock.withLock { acceptedResultStates } }
    var allAcceptedResultsBindRegisteredReports: Bool { lock.withLock {
        acceptedResultBindings.allSatisfy { bytes, report in
            guard let result = try? decodeOperationResultV1(bytes),
                  let digest = try? canonicalHomebrewContainmentReportDigest(report)
            else { return false }
            return result.containmentReportDigest
                == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(digest)
                && result.postStateDigest == report.postStateDigest
        }
    } }
    func bindTerminalReport(_ bytes: Data) throws {
        let report = try decodeHomebrewContainmentReportV1(bytes)
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try canonicalHomebrewContainmentReportDigest(report)
        )
        lock.withLock { terminalReports[digest] = report }
    }
    func ports() -> HomebrewRemoteOperationHTTPPorts {
        HomebrewRemoteOperationHTTPPorts(
            receiveOffer: { nil },
            acknowledge: { try TapTransport.acknowledgementReceipt($0) },
            start: { try TapTransport.startReceipt($0) },
            outputChunk: { _ in Data() },
            result: { [self] request in
                let receipt = try resultReceipt(request)
                lock.withLock {
                    storedResultRequests.append(request)
                    storedResultReceiptBytes = receipt
                }
                return receipt
            },
            failure: { try TapTransport.failureReceipt($0) }
        )
    }
    private static func failureReceipt(_ bytes: Data) throws -> Data {
        let request = try decodeOperationFailureRequestV1(bytes)
        return try json(["schemaId": "urn:brewmdm:protocol:operation-failure-receipt:v1", "protocolVersion": 1, "operationId": request.operationId, "deliveryAttemptId": request.deliveryAttemptId, "offerDigest": request.offerDigest, "journalDigest": request.journalDigest, "stage": request.stage, "failureReason": request.failureReason, "targetState": "failed", "acceptedAt": 2])
    }

    private static func acknowledgementReceipt(_ bytes: Data) throws -> Data {
        let request = try decodeOperationAcknowledgementRequestV1(bytes)
        return try json(["schemaId": "urn:brewmdm:protocol:operation-acknowledgement-receipt:v1", "protocolVersion": 1, "operationId": request.operationId, "deliveryAttemptId": request.deliveryAttemptId, "offerDigest": request.offerDigest, "journalDigest": request.journalDigest, "state": "acknowledged", "acceptedAt": 2])
    }
    private static func startReceipt(_ bytes: Data) throws -> Data {
        let request = try decodeOperationStartRequestV1(bytes)
        return try json(["schemaId": "urn:brewmdm:protocol:operation-start-receipt:v1", "protocolVersion": 1, "operationId": request.operationId, "deliveryAttemptId": request.deliveryAttemptId, "offerDigest": request.offerDigest, "state": "running", "policyIdentity": ["effectiveRevision": request.policyIdentity.effectiveRevision, "authenticatedEnvelopeDigest": request.policyIdentity.authenticatedEnvelopeDigest], "acceptedAt": 2])
    }
    private func resultReceipt(_ bytes: Data) throws -> Data {
        let result = try decodeOperationResultV1(bytes)
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashOperationV1(.outputManifest(result.outputManifest))
        )
        let report = try lock.withLock { () throws -> HomebrewContainmentReportV1 in
            guard let report = terminalReports[result.containmentReportDigest] else {
                throw FixtureServerError.conflict
            }
            return report
        }
        guard result.postStateDigest == report.postStateDigest else {
            throw FixtureServerError.conflict
        }
        let targetState: String = switch report.outcome {
        case .executedContained, .executedWithAdmittedDivergence:
            "succeeded"
        default:
            "failed"
        }
        lock.withLock {
            acceptedResultBindings.append((bytes, report))
            acceptedResultStates.append(targetState)
        }
        return try Self.json(["schemaId": "urn:brewmdm:protocol:operation-result-receipt:v1", "protocolVersion": 1, "operationId": result.operationId, "deliveryAttemptId": result.deliveryAttemptId, "offerDigest": result.offerDigest, "containmentReportDigest": result.containmentReportDigest, "outputManifestDigest": digest, "targetState": targetState, "acceptedAt": 2])
    }
    private static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

// This fixture deliberately crosses the production assembly point. Its only
// doubles are system boundaries: policy/state observation, a launch counter,
// and the server terminal-state machine. The journal, adapter, coordinator,
// latch, and recorder are the production implementations.
private final class ProductionTapJournalMatrixFixture: @unchecked Sendable {
    let recorder: RecordingTapAttemptEventRecorder
    let store: ProductionMatrixJournalStore
    let transport: TapTransport
    let launcher: ProductionMatrixTapLauncher
    let offer: TapOperationOfferV1
    let offerBytes: Data
    private let directory: ProductionMatrixDirectory
    private let coordinator: HomebrewContainmentCoordinator
    private let bindingProvider: ProductionMatrixBindingProvider
    private let callLock = NSLock()
    private var calls = 0

    init(crashAtSequence: UInt64?) async throws {
        let policy = try await productionMatrixPolicyContext()
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x11, count: 32)
        )
        offer = try buildTapOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000071",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000071",
            requestDigest: digest,
            targetBinding: .init(
                endpointId: "30000000-0000-4000-8000-000000000001",
                deviceKeyId: "40000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: digest, authorityVersion: 1
            ),
            tap: .init(name: "acme/tools", gitRemoteURL: "https://github.com/acme/homebrew-tools"),
            policyIdentity: .init(
                effectiveRevision: policy.effectiveRevision,
                authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest
            ), offeredAt: 1, leaseExpiresAt: 100
        ))
        offerBytes = try JSONEncoder().encode(offer)
        directory = try ProductionMatrixDirectory()
        recorder = RecordingTapAttemptEventRecorder(crashAtSequence: crashAtSequence)
        store = ProductionMatrixJournalStore(
            directory: directory.path, recorder: recorder
        )
        transport = TapTransport()
        launcher = ProductionMatrixTapLauncher()
        let binding = HomebrewContainmentRemoteTargetBinding(
            endpointID: offer.targetBinding.endpointId,
            deviceKeyID: offer.targetBinding.deviceKeyId,
            deviceKeyFingerprint: offer.targetBinding.deviceKeyFingerprint,
            authorityVersion: offer.targetBinding.authorityVersion
        )
        bindingProvider = ProductionMatrixBindingProvider(binding: binding)
        let reports = ProductionMatrixReportSink(transport: transport)
        let state = try HomebrewAuthoritativePackageState(entries: [])
        coordinator = HomebrewContainmentCoordinator(
            policyProvider: ProductionMatrixPolicyProvider(policy: policy),
            predictor: ProductionMatrixPlanPredictor(),
            stateCollector: ProductionMatrixStateCollector(state: state),
            executor: ProductionMatrixFixedExecutor(),
            tapExecutor: TapOperationExecutor(launcher: launcher),
            reportSink: reports,
            reportLatch: directory.latch(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )
    }

    var makeTapWorkerCalls: Int { callLock.withLock { calls } }

    func makeWorker() -> TapOperationJournalWorker {
        callLock.withLock { calls += 1 }
        return HomebrewRemoteOperationComposition.makeTapWorker(
            journalStore: store,
            client: HomebrewRemoteOperationClient(
                ports: transport.ports(), now: { 2 }, wait: { _ in }
            ),
            targetBindingProvider: bindingProvider,
            coordinator: coordinator,
            now: { 2 },
            recorder: recorder
        )
    }
}

private final class ProductionMatrixJournalStore: TapOperationJournalPersisting, @unchecked Sendable {
    private let base: DarwinTapOperationJournal
    private let recorder: RecordingTapAttemptEventRecorder
    private let lock = NSLock()
    private var directoryFsyncSequences: [TapOperationJournalState: UInt64] = [:]

    init(directory: String, recorder: RecordingTapAttemptEventRecorder) {
        base = DarwinTapOperationJournal(testDirectory: directory)
        self.recorder = recorder
    }

    func read() throws -> TapOperationJournalRecord? { try base.read() }

    func replaceDurably(
        _ record: TapOperationJournalRecord, recorder _: any TapAttemptEventRecording
    ) throws {
        try base.replaceDurably(record, recorder: recorder)
        guard let sequence = recorder.events.last(where: {
            $0.boundary == .journalDirectoryFsync && $0.phase == .did
        })?.sequence else { return }
        lock.withLock { directoryFsyncSequences[record.state] = sequence }
    }

    func retireDurably(
        _ record: TapOperationJournalRecord, recorder: any TapAttemptEventRecording
    ) throws {
        try base.retireDurably(record, recorder: recorder)
    }

    func directoryFsyncSequence(for state: TapOperationJournalState) -> UInt64? {
        lock.withLock { directoryFsyncSequences[state] }
    }
}

private actor ProductionMatrixPolicyProvider: HomebrewPolicyEnforcementContextProviding {
    private let policy: PolicyEnforcementContext
    init(policy: PolicyEnforcementContext) { self.policy = policy }
    func enforcementContext() throws -> PolicyEnforcementContext { policy }
}

private actor ProductionMatrixStateCollector: HomebrewAuthoritativeStateCollecting {
    private let state: HomebrewAuthoritativePackageState
    init(state: HomebrewAuthoritativePackageState) { self.state = state }
    func collect() throws -> HomebrewAuthoritativePackageState { state }
}

private actor ProductionMatrixPlanPredictor: HomebrewDependencyPlanPredicting {
    func predict(
        operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1
    ) throws -> HomebrewDependencyPlanV2 { throw TapTestError.simulatedCrash }
}

private actor ProductionMatrixFixedExecutor: HomebrewFixedOperationExecuting {
    func execute(
        operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1
    ) throws {}
}

private actor ProductionMatrixTapLauncher: TapOperationLaunching {
    private(set) var count = 0
    func launch(arguments _: [String], environment _: [String: String]) throws { count += 1 }
}

private actor ProductionMatrixBindingProvider:
    HomebrewContainmentRemoteTargetBindingProviding
{
    private let binding: HomebrewContainmentRemoteTargetBinding
    init(binding: HomebrewContainmentRemoteTargetBinding) { self.binding = binding }
    func currentTargetBinding() throws -> HomebrewContainmentRemoteTargetBinding { binding }
}

private actor ProductionMatrixReportSink: HomebrewContainmentReportSinking {
    private let transport: TapTransport
    init(transport: TapTransport) { self.transport = transport }
    func submit(_ report: HomebrewContainmentReportV1) throws {
        try transport.bindTerminalReport(encodeHomebrewContainmentReportTransportV1(report))
    }
}

private final class ProductionMatrixDirectory: @unchecked Sendable {
    let path: String

    init() throws {
        path = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-tap-matrix-\(UUID().uuidString)", directoryHint: .isDirectory)
            .path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        guard chown(path, geteuid(), getegid()) == 0, chmod(path, S_IRWXU) == 0 else {
            throw TapTestError.simulatedCrash
        }
    }

    func latch() -> DarwinHomebrewContainmentReportLatch {
        DarwinHomebrewContainmentReportLatch(
            testDirectory: path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }
}

private actor ProductionMatrixPolicyStore: PolicyTrustStore {
    private var record: PolicyTrustStoreRecord
    init(record: PolicyTrustStoreRecord) { self.record = record }
    func transaction<Result: Sendable>(
        _ body: @Sendable (PolicyTrustStoreRecord) throws -> PolicyTrustStoreMutation<Result>
    ) throws -> Result {
        switch try body(record) {
        case .noChange(let result): return result
        case .replace(let state, let result):
            record = .valid(state)
            return result
        }
    }
}

private func productionMatrixPolicyContext() async throws -> PolicyEnforcementContext {
    let payload = EffectivePolicyPayloadV2(
        formulae: .init(admission: .open, allowed: [], required: [], prohibited: []),
        casks: .init(admission: .open, allowed: [], required: [], prohibited: []),
        allowedTaps: ["acme/tools"]
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    let key = P256.Signing.PrivateKey()
    let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
    let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
    let pinnedTrust = PolicyPinnedTrustV2(
        instanceId: "20000000-0000-4000-8000-000000000002",
        deviceId: "30000000-0000-4000-8000-000000000003",
        policyKeyEpoch: 7, policyRootPublicKey: publicKey, policyRootFingerprint: fingerprint
    )
    var envelope = EffectivePolicyEnvelopeV2(
        instanceId: pinnedTrust.instanceId, deviceId: pinnedTrust.deviceId,
        baselineRevision: 11, effectiveRevision: 13, signingKeyEpoch: pinnedTrust.policyKeyEpoch,
        issuedAt: 1_800_000_000, payload: payload,
        canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: payloadBytes))
        ), canonicalPayloadLength: UInt64(payloadBytes.count),
        signatures: [.init(
            epoch: pinnedTrust.policyKeyEpoch,
            signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                    try key.signature(for: Data()).rawRepresentation
                )
            )
        )]
    )
    envelope.signatures[0].signature = try DeviceAuthenticationProtocolV1
        .normalizeP1363Signature(EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            try key.signature(for: EffectivePolicyProtocolV2.buildSignedBytes(envelope)).rawRepresentation
        ))
    let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
        pinnedTrust: pinnedTrust, envelope: envelope
    )
    return try await PolicyTrustManager(
        store: ProductionMatrixPolicyStore(record: .valid(state))
    ).enforcementContext(authority: .init(
        instanceId: pinnedTrust.instanceId, deviceId: pinnedTrust.deviceId,
        activeDeviceKeyFingerprint: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x44, count: EffectivePolicyV2Generated.payloadDigestBytes)
        ), deviceAuthorityVersion: 1, canonicalOrigin: "https://control.brewmdm.example",
        expectedPolicyKeyEpoch: pinnedTrust.policyKeyEpoch
    ))
}
