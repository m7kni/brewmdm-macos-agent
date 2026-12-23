import BrewMDMProtocol
import Foundation
import Testing
import os

@testable import BrewMDMMacOSProcess

@Suite("a refused receipt holds package work and lets read-only commands run")
struct HomebrewRefusedReceiptCommandTests {
    @Test("a refused failure receipt", arguments: [false, true])
    func refusedFailureReceipt(lost: Bool) async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        try await fixture.committer.persistPrelaunchFailure(
            fixture.prelaunchFailure(.policyChanged))
        let server = ReceiptServer(refusal: lost ? .deliveryFailed : .refused)
        let worker = try server.worker(for: fixture)

        #expect(await worker.runCycle() == server.retry)

        // A report that did not arrive says nothing about the server's answer.
        #expect(server.polls == (lost ? [] : ["command-poll"]))
        #expect(server.waiting == (lost ? [] : [true]))

        server.accept()
        #expect(await worker.runCycle() == .immediateRepoll)

        #expect(server.polls.suffix(2) == ["command-poll", "offer-poll"])
        #expect(server.waiting.last == false)
        #expect(try #require(try fixture.journal.read()).failureReceipt != nil)
    }

    @Test("a refused output receipt")
    func refusedOutputReceipt() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) }
        ))
        let start = fixture.startContext()
        try await committer.acceptStart(start)
        try await committer.beginOutputCapture()
        var report = fixture.report
        report.preStateDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            start.preStateDigest
        )
        try await committer.persistTerminalDecision(.report(
            report, canonicalDigest: try canonicalHomebrewContainmentReportDigest(report)
        ))
        try await committer.persistOutputCapture(HomebrewOperationOutputCapture(
            summary: OperationOutputSummaryV1(
                stdoutCategories: ["progress-install"], stderrCategories: [],
                termination: "succeeded"
            ),
            truncated: false,
            succeeded: true
        ))
        let server = ReceiptServer(refusal: .refused)
        let worker = try server.worker(for: fixture)

        #expect(await worker.runCycle() == server.retry)

        #expect(server.polls == ["command-poll"])
        #expect(server.waiting == [true])
        #expect(try #require(try fixture.journal.read()).outputChunkReceipt == nil)

        server.accept()
        _ = await worker.runCycle()

        #expect(server.waiting.last == false)
        #expect(try #require(try fixture.journal.read()).outputChunkReceipt != nil)
    }
}

private final class ReceiptServer: Sendable {
    private struct State {
        var accepting = false
        var polls: [String] = []
        var waiting: [Bool] = []
    }

    private let refusal: HomebrewRemoteOperationClientError
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(refusal: HomebrewRemoteOperationClientError) { self.refusal = refusal }

    var polls: [String] { state.withLock { $0.polls } }
    var waiting: [Bool] { state.withLock { $0.waiting } }
    var retry: HomebrewRemoteOperationWorkerCycleOutcome {
        .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds)
    }

    func accept() { state.withLock { $0.accepting = true } }

    private func receipt(_ make: () throws -> Data) throws -> Data {
        guard state.withLock({ $0.accepting }) else { throw refusal }
        return try make()
    }

    func worker(for fixture: JournalFixture) throws -> HomebrewRemoteOperationWorker {
        let client = HomebrewRemoteOperationClient(
            ports: HomebrewRemoteOperationHTTPPorts(
                receiveCommandOffer: { [state] in
                    state.withLock { $0.polls.append("command-poll") }
                    return nil
                },
                receiveOffer: { [state] in
                    state.withLock { $0.polls.append("offer-poll") }
                    return nil
                },
                acknowledge: { _ in Data() }, start: { _ in Data() },
                outputChunk: { bytes in
                    try self.receipt { try JournalFixture.outputChunkReceipt(for: bytes) }
                },
                result: { _ in Data() },
                failure: { bytes in
                    try self.receipt { try JournalFixture.failureReceipt(for: bytes) }
                }
            ),
            now: { 100 },
            wait: { _ in }
        )
        return HomebrewRemoteOperationWorker(
            client: client,
            committer: HomebrewRemoteOperationJournalCommitter(
                journal: fixture.journal, client: client, now: { 100 }),
            runner: StoppedRunner(),
            reportWaiting: { [state] value in state.withLock { $0.waiting.append(value) } }
        )
    }
}

private struct StoppedRunner: HomebrewRemoteOperationWorkerRunning {
    func run(
        _: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        .journalAuthorityUnavailableOrCorrupt
    }
}
