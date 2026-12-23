import BrewMDMProtocol
import Foundation
import Testing
import os

@testable import BrewMDMMacOSProcess

@Suite("a lost or refused report does not stop later remote work")
struct HomebrewReportWedgeTests {
    @Test("a new attempt replaces a journal that was left while the command ran")
    func newAttemptReplacesAReceivedJournal() async throws {
        let directory = try wedgeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = DarwinHomebrewReadOnlyCommandJournal(testDirectory: directory.path)
        let server = WedgeServer()
        let executor = WedgeExecutor(hangFirst: true)
        let interrupted = wedgeWorker(journal, server, executor, clock: WedgeClock())
        let first = try wedgeOffer(attempt: 1)
        let running = Task { await interrupted.run(first) }
        await executor.waitForRuns(1)

        let restarted = wedgeWorker(journal, server, executor, clock: WedgeClock())
        let second = try wedgeOffer(attempt: 2)
        let delivered = await restarted.run(second)

        #expect(delivered)
        #expect(await server.resultAttempts == [wedgeAttempt(2)])
        running.cancel()
        _ = await running.value
    }

    @Test("a new attempt after the output was accepted reports the run that already happened")
    func newAttemptReportsTheEarlierRun() async throws {
        let directory = try wedgeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = DarwinHomebrewReadOnlyCommandJournal(testDirectory: directory.path)
        let server = WedgeServer()
        let executor = WedgeExecutor(hangFirst: false)
        let worker = wedgeWorker(journal, server, executor, clock: WedgeClock())
        let first = try wedgeOffer(attempt: 1)
        await server.setOutputFailure(.deliveryFailed)
        #expect(await worker.run(first) == false)
        await server.setOutputFailure(nil)
        #expect(await worker.drain())

        let second = try wedgeOffer(attempt: 2)
        let delivered = await worker.run(second)

        #expect(delivered)
        #expect(await server.resultAttempts == [wedgeAttempt(2)])
        #expect(await executor.runs == 1)
    }

    @Test("a command report the server keeps refusing is given up, but not at once")
    func refusedCommandReportIsGivenUp() async throws {
        let directory = try wedgeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = DarwinHomebrewReadOnlyCommandJournal(testDirectory: directory.path)
        let server = WedgeServer()
        await server.setResultFailure(.refused)
        let executor = WedgeExecutor(hangFirst: false)
        let clock = WedgeClock()
        let worker = wedgeWorker(journal, server, executor, clock: clock)
        let first = try wedgeOffer(attempt: 1)
        #expect(await worker.run(first) == false)
        #expect(await worker.drain() == false)

        var givenUp = false
        for _ in 0 ..< 10 where !givenUp {
            clock.advance(120)
            givenUp = await worker.drain()
        }

        #expect(givenUp)
        let sends = await server.resultSends
        // A restart remembers the decision, and the same attempt is not run again.
        let restarted = wedgeWorker(journal, server, executor, clock: clock)
        #expect(await restarted.drain())
        #expect(await restarted.run(first) == false)
        #expect(await server.resultSends == sends)
        #expect(await executor.runs == 1)
    }

    @Test("a command report that only fails to arrive is never given up")
    func undeliveredCommandReportIsKept() async throws {
        let directory = try wedgeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = DarwinHomebrewReadOnlyCommandJournal(testDirectory: directory.path)
        let server = WedgeServer()
        await server.setResultFailure(.deliveryFailed)
        let clock = WedgeClock()
        let worker = wedgeWorker(journal, server, WedgeExecutor(hangFirst: false), clock: clock)
        let first = try wedgeOffer(attempt: 1)
        #expect(await worker.run(first) == false)
        for _ in 0 ..< 10 {
            clock.advance(3600)
            #expect(await worker.drain() == false)
        }
        await server.setResultFailure(nil)
        #expect(await worker.drain())
        #expect(await server.resultAttempts == [wedgeAttempt(1)])
    }

    @Test("a command whose report was given up does not hide the other work")
    func givenUpCommandIsSkippedByThePoller() async throws {
        let command = try wedgeOffer(attempt: 1)
        let bytes = try JSONEncoder().encode(command)
        let client = HomebrewRemoteOperationClient(
            ports: HomebrewRemoteOperationHTTPPorts(
                receiveCommandOffer: { bytes }, receiveOffer: { nil },
                acknowledge: { _ in Data() }, start: { _ in Data() },
                outputChunk: { _ in Data() }, result: { _ in Data() }
            ), now: { 1 }, wait: { _ in }
        )

        #expect(try await client.receiveNextOffer() == .command(command))
        #expect(try await client.receiveNextOffer(skippingCommand: { $0 == command }) == nil)
    }

    @Test("a given-up attempt that never ran is not run when it is offered again")
    func givenUpAttemptIsNeverRun() throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        fixture.journal.refusals.giveUp(fixture.offer.deliveryAttemptId)

        #expect(try fixture.committer.recoverOperation() == nil)
        #expect(throws: HomebrewRemoteOperationJournalError.conflict) {
            try fixture.committer.persistReceivedOffer(fixture.offer)
        }
    }

    @Test("a 401 gives a package report up only once a new session is answered", arguments: [false, true])
    func unauthorizedNeedsAnAnsweredPoll(pollAnswered: Bool) async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        try await fixture.committer.persistPrelaunchFailure(
            fixture.prelaunchFailure(.policyChanged))
        let clock = WedgeClock()
        let committer = HomebrewRemoteOperationJournalCommitter(
            journal: fixture.journal,
            client: HomebrewRemoteOperationClient(
                ports: HomebrewRemoteOperationHTTPPorts(
                    receiveOffer: { nil }, acknowledge: { _ in Data() }, start: { _ in Data() },
                    outputChunk: { _ in Data() }, result: { _ in Data() },
                    failure: { _ in throw HomebrewRemoteOperationClientError.unauthorized },
                    confirmSession: {
                        if !pollAnswered { throw HomebrewRemoteOperationClientError.deliveryFailed }
                    }
                ),
                now: { 100 }, wait: { _ in }
            ),
            now: { clock.now }
        )

        var givenUp = false
        for _ in 0 ..< 10 where !givenUp {
            do {
                try await committer.deliverPendingFailure()
                givenUp = true
            } catch { clock.advance(120) }
        }

        #expect(givenUp == pollAnswered)
    }

    @Test("a package failure report the server keeps refusing no longer blocks recovery")
    func refusedPackageReportIsGivenUp() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        try await fixture.committer.persistPrelaunchFailure(
            fixture.prelaunchFailure(.policyChanged))
        let clock = WedgeClock()
        let committer = HomebrewRemoteOperationJournalCommitter(
            journal: fixture.journal,
            client: HomebrewRemoteOperationClient(
                ports: fixture.ports(failure: { _ in throw HomebrewRemoteOperationClientError.refused }),
                now: { 100 }, wait: { _ in }
            ),
            now: { clock.now }
        )

        var givenUp = false
        for _ in 0 ..< 10 where !givenUp {
            do {
                try await committer.deliverPendingFailure()
                givenUp = true
            } catch { clock.advance(120) }
        }

        #expect(givenUp)
        #expect(try committer.recoverOperation() == nil)
    }
}

private func wedgeDirectory() throws -> URL {
    let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        .appending(path: "brewmdm-wedge-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

private func wedgeAttempt(_ number: Int) -> String {
    "20000000-0000-4000-8000-00000000000\(number)"
}

private func wedgeDigest(_ byte: UInt8) -> String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
}

private func wedgeOffer(attempt: Int) throws -> CommandOfferV1 {
    try buildCommandOfferV1(CommandOfferDraftV1(
        operationId: "10000000-0000-4000-8000-000000000001",
        deliveryAttemptId: wedgeAttempt(attempt),
        requestDigest: wedgeDigest(0x10),
        targetBinding: TargetBindingV1(
            endpointId: "30000000-0000-4000-8000-000000000001",
            deviceKeyId: "40000000-0000-4000-8000-000000000001",
            deviceKeyFingerprint: wedgeDigest(0x20), authorityVersion: 1
        ),
        subcommand: "doctor", mutating: false, target: nil, flags: [],
        policyIdentity: PolicyIdentityV1(effectiveRevision: 1, authenticatedEnvelopeDigest: wedgeDigest(0x30)),
        offeredAt: 1, leaseExpiresAt: 2
    ))
}

private func wedgeWorker(
    _ journal: DarwinHomebrewReadOnlyCommandJournal, _ server: WedgeServer,
    _ executor: WedgeExecutor, clock: WedgeClock
) -> HomebrewReadOnlyCommandWorker {
    let client = HomebrewRemoteOperationClient(
        ports: HomebrewRemoteOperationHTTPPorts(
            receiveOffer: { nil }, acknowledge: { _ in Data() }, start: { _ in Data() },
            outputChunk: { _ in Data() },
            commandOutputChunk: { try await server.output($0) },
            result: { _ in Data() },
            commandResult: { try await server.result($0) }
        ), now: { 1 }, wait: { _ in }
    )
    return HomebrewReadOnlyCommandWorker(
        journal: journal, client: client, executor: executor, now: { clock.now }
    )
}

private final class WedgeClock: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: UInt64(1000))
    var now: UInt64 { value.withLock { $0 } }
    func advance(_ seconds: UInt64) { value.withLock { $0 += seconds } }
}

private actor WedgeExecutor: HomebrewReadOnlyCommandExecuting {
    private(set) var runs = 0
    private let hangFirst: Bool

    init(hangFirst: Bool) { self.hangFirst = hangFirst }

    func waitForRuns(_ count: Int) async {
        while runs < count { await Task.yield() }
    }

    func executeCapturing(_: HomebrewReadOnlyCommand) async -> HomebrewReadOnlyCommandExecution {
        runs += 1
        if hangFirst, runs == 1 { try? await Task.sleep(for: .seconds(3600)) }
        return HomebrewReadOnlyCommandExecution(
            capture: HomebrewOperationOutputCapture(
                summary: OperationOutputSummaryV1(
                    stdoutCategories: ["unrecognised"], stderrCategories: [], termination: "exited-nonzero"
                ), truncated: true, succeeded: false
            ), exitStatus: 2
        )
    }
}

private actor WedgeServer {
    private(set) var resultAttempts: [String] = []
    private(set) var resultSends = 0
    private var outputFailure: HomebrewRemoteOperationClientError?
    private var resultFailure: HomebrewRemoteOperationClientError?

    func setOutputFailure(_ failure: HomebrewRemoteOperationClientError?) { outputFailure = failure }
    func setResultFailure(_ failure: HomebrewRemoteOperationClientError?) { resultFailure = failure }

    func output(_ body: Data) throws -> Data {
        if let outputFailure { throw outputFailure }
        let chunk = try decodeOperationOutputChunkV1(body)
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_output_chunk_receipt,
            "protocolVersion": 1, "operationId": chunk.operationId,
            "deliveryAttemptId": chunk.deliveryAttemptId, "offerDigest": chunk.offerDigest,
            "ordinal": chunk.ordinal, "payloadDigest": chunk.payloadDigest, "acceptedAt": 1,
        ], options: [.sortedKeys])
    }

    func result(_ body: Data) throws -> Data {
        resultSends += 1
        if let resultFailure { throw resultFailure }
        let result = try decodeCommandResultV1(body)
        resultAttempts.append(result.deliveryAttemptId)
        let manifest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashOperationV1(.outputManifest(result.outputManifest))
        )
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.command_result_receipt,
            "protocolVersion": 1, "operationId": result.operationId,
            "deliveryAttemptId": result.deliveryAttemptId, "offerDigest": result.offerDigest,
            "outputManifestDigest": manifest, "targetState": "succeeded", "acceptedAt": 1,
        ], options: [.sortedKeys])
    }
}
