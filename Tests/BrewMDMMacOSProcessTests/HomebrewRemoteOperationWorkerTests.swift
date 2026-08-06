import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("remote operation worker")
struct HomebrewRemoteOperationWorkerTests {
    @Test("an empty long poll returns immediate repoll without creating a journal")
    func emptyPollImmediatelyRepolls() async throws {
        let fixture = try WorkerFixture(poll: { nil })

        #expect(await fixture.worker(runner: WorkerRunner(
            journal: nil, events: fixture.events, disposition: .terminalReplay
        )).runCycle() == .immediateRepoll)
        #expect(try fixture.journal.read() == nil)
        #expect(await fixture.events.values == ["poll"])
    }

    @Test("a polled offer is durable before the adapter receives it")
    func offerIsPersistedBeforeAdapterRun() async throws {
        let fixture = try WorkerFixture(poll: { try fixtureOffer() })
        let runner = WorkerRunner(
            journal: fixture.journal,
            events: fixture.events,
            disposition: .terminalReplay
        )

        #expect(await fixture.worker(runner: runner).runCycle() == .operationProcessed)
        #expect(await fixture.events.values == ["poll", "run-received"])
    }

    @Test("a preexisting journal runs before another offer is polled")
    func recoveredJournalPrecedesPoll() async throws {
        let fixture = try WorkerFixture(poll: { nil })
        _ = try fixture.committer.persistReceivedOffer(fixture.offer)
        let runner = WorkerRunner(
            journal: fixture.journal,
            events: fixture.events,
            disposition: .terminalReplay
        )

        #expect(await fixture.worker(runner: runner).runCycle() == .immediateRepoll)
        #expect(await fixture.events.values == ["run-received", "poll"])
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
}

private final class WorkerFixture: @unchecked Sendable {
    let directory: URL
    let journal: DarwinHomebrewRemoteOperationJournal
    let committer: HomebrewRemoteOperationJournalCommitter
    let client: HomebrewRemoteOperationClient
    let offer: OperationOfferV1
    let events = WorkerEvents()

    init(poll: @escaping @Sendable () async throws -> OperationOfferV1?) throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-worker-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chmod(directory.path, S_IRWXU) == 0 else { throw WorkerFixtureError.unavailable }
        journal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path)
        offer = try fixtureOffer()
        let ports = HomebrewRemoteOperationHTTPPorts(
            longPollOffer: { [events] in
                await events.append("poll")
                return try await poll().map { try JSONEncoder().encode($0) }
            },
            acknowledge: { _ in Data() }, start: { _ in Data() },
            outputChunk: { _ in Data() }, result: { _ in Data() }
        )
        client = HomebrewRemoteOperationClient(ports: ports, now: { 100 }, wait: { _ in })
        committer = HomebrewRemoteOperationJournalCommitter(
            journal: journal, client: client, now: { 100 }
        )
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func worker(
        runner: any HomebrewRemoteOperationWorkerRunning
    ) -> HomebrewRemoteOperationWorker {
        HomebrewRemoteOperationWorker(client: client, committer: committer, runner: runner)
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

private actor WorkerEvents {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

private enum WorkerFixtureError: Error { case unavailable }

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

private func workerDigestText(_ byte: UInt8) -> String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(repeating: byte, count: Int(CommandLimitsV1.digestBytes))
    )
}
