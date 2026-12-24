import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMMacOSProcess

@Suite("read-only command journal worker")
struct HomebrewReadOnlyCommandWorkerTests {
    @Test("a delayed write error at close stops publication and never closes the descriptor again")
    func failedClose() async throws {
        let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let closes = Mutex(0)
        let journal = DarwinHomebrewReadOnlyCommandJournal(testDirectory: directory.path, closeWriter: { descriptor in
            let first = closes.withLock { count in
                count += 1
                return count == 1
            }
            if first { _ = Darwin.close(descriptor) }
            errno = ENOSPC
            return -1
        })
        let worker = HomebrewReadOnlyCommandWorker(
            journal: journal,
            client: HomebrewRemoteOperationClient(ports: commandPorts(), now: { 1 }, wait: { _ in }),
            executor: FixedCommandExecutor(), now: { 1 }
        )
        let offer = try commandOffer(subcommand: "doctor", mutating: false, target: nil)
        let delivered = await worker.run(offer)
        #expect(!delivered)
        #expect(closes.withLock { $0 } == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("a persisted output receipt is replayed into the exact command result")
    func durableResultIsReplayed() async throws {
        let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-command-worker-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = DarwinHomebrewReadOnlyCommandJournal(testDirectory: directory.path)
        let offer = try commandOffer(subcommand: "doctor", mutating: false, target: nil)
        let sent = CommandWorkerBodies()
        let first = HomebrewRemoteOperationClient(
            ports: commandPorts(
                output: { body in
                    await sent.append(body)
                    return try outputReceipt(for: body)
                },
                result: { body in
                    await sent.append(body)
                    throw CommandWorkerError.unavailable
                }
            ), now: { 1 }, wait: { _ in }
        )
        let worker = HomebrewReadOnlyCommandWorker(
            journal: journal, client: first,
            executor: FixedCommandExecutor(), now: { 1 }
        )

        let initialDelivery = await worker.run(offer)
        #expect(!initialDelivery)
        let initial = await sent.values
        #expect(initial.count == Int(OperationTransportLimitsV1.maximumDeliveryAttempts) + 1)
        #expect(try decodeOperationOutputChunkV1(initial[0]).ordinal == 0)
        let durableResult = try #require(initial.last)
        #expect(try decodeCommandResultV1(durableResult).exitStatus == 2)

        let replayed = CommandWorkerBodies()
        let second = HomebrewRemoteOperationClient(
            ports: commandPorts(result: { body in
                await replayed.append(body)
                return try commandReceipt(for: body)
            }), now: { 1 }, wait: { _ in }
        )
        let restarted = HomebrewReadOnlyCommandWorker(
            journal: journal, client: second,
            executor: FixedCommandExecutor(), now: { 1 }
        )
        let replayDelivered = await restarted.drain()
        let replayedBodies = await replayed.values
        #expect(replayDelivered)
        #expect(replayedBodies == [durableResult])
    }
}

private struct FixedCommandExecutor: HomebrewReadOnlyCommandExecuting {
    func executeCapturing(_: HomebrewReadOnlyCommand) async -> HomebrewReadOnlyCommandExecution {
        HomebrewReadOnlyCommandExecution(
            capture: HomebrewOperationOutputCapture(
                summary: OperationOutputSummaryV1(
                    stdoutCategories: ["unrecognised"], stderrCategories: [],
                    termination: "exited-nonzero"
                ), truncated: true, succeeded: false
            ), exitStatus: 2
        )
    }
}

private actor CommandWorkerBodies {
    private(set) var values: [Data] = []
    func append(_ value: Data) { values.append(value) }
}

private enum CommandWorkerError: Error { case unavailable }

private func commandPorts(
    output: @escaping @Sendable (Data) async throws -> Data = { try outputReceipt(for: $0) },
    result: @escaping @Sendable (Data) async throws -> Data = { try commandReceipt(for: $0) }
) -> HomebrewRemoteOperationHTTPPorts {
    HomebrewRemoteOperationHTTPPorts(
        receiveOffer: { nil }, acknowledge: { _ in Data() }, start: { _ in Data() },
        outputChunk: { _ in Data() }, commandOutputChunk: output,
        result: { _ in Data() }, commandResult: result,
        failure: { _ in Data() }, commandFailure: { _ in Data() }
    )
}

private func outputReceipt(for bytes: Data) throws -> Data {
    let chunk = try decodeOperationOutputChunkV1(bytes)
    return try JSONSerialization.data(withJSONObject: [
        "schemaId": OperationSchemaIDsV1.operation_output_chunk_receipt,
        "protocolVersion": 1, "operationId": chunk.operationId,
        "deliveryAttemptId": chunk.deliveryAttemptId, "offerDigest": chunk.offerDigest,
        "ordinal": chunk.ordinal, "payloadDigest": chunk.payloadDigest, "acceptedAt": 1,
    ], options: [.sortedKeys])
}

private func commandReceipt(for bytes: Data) throws -> Data {
    let result = try decodeCommandResultV1(bytes)
    let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        try hashOperationV1(.outputManifest(result.outputManifest))
    )
    return try JSONSerialization.data(withJSONObject: [
        "schemaId": OperationSchemaIDsV1.command_result_receipt,
        "protocolVersion": 1, "operationId": result.operationId,
        "deliveryAttemptId": result.deliveryAttemptId, "offerDigest": result.offerDigest,
        "outputManifestDigest": digest, "targetState": "succeeded", "acceptedAt": 1,
    ], options: [.sortedKeys])
}
