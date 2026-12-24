import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import os

package enum HomebrewReadOnlyCommandJournalError: Error, Equatable, Sendable {
    case unavailable
    case corrupt
    case conflict
}

// This is deliberately a separate file from the containment operation journal.
// A command journal has no pre-state, containment report, acknowledgement, or
// start record because accepting any of those would imply a mutation boundary
// that the command path never enters.
private struct HomebrewReadOnlyCommandJournalEnvelope: Codable, Sendable {
    let schema: String
    let version: UInt64
    let offer: Data
    let phase: String
    let outputChunk: Data?
    let outputReceipt: Data?
    let resultJournalDigest: String?
    let result: Data?
    let resultReceipt: Data?
    let failureJournalDigest: String?
    let failure: Data?
    let failureReceipt: Data?
    let integrity: String

    static let schemaID = "urn:brewmdm:macos-read-only-command-journal:v1"

    init(
        offer: Data,
        phase: String,
        outputChunk: Data? = nil,
        outputReceipt: Data? = nil,
        resultJournalDigest: String? = nil,
        result: Data? = nil,
        resultReceipt: Data? = nil,
        failureJournalDigest: String? = nil,
        failure: Data? = nil,
        failureReceipt: Data? = nil
    ) throws {
        schema = Self.schemaID
        version = 1
        self.offer = offer
        self.phase = phase
        self.outputChunk = outputChunk
        self.outputReceipt = outputReceipt
        self.resultJournalDigest = resultJournalDigest
        self.result = result
        self.resultReceipt = resultReceipt
        self.failureJournalDigest = failureJournalDigest
        self.failure = failure
        self.failureReceipt = failureReceipt
        integrity = try Self.digest(
            offer: offer, phase: phase, outputChunk: outputChunk, outputReceipt: outputReceipt,
            resultJournalDigest: resultJournalDigest, result: result, resultReceipt: resultReceipt,
            failureJournalDigest: failureJournalDigest, failure: failure,
            failureReceipt: failureReceipt
        )
        try validate()
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema, version, offer, phase, outputChunk, outputReceipt, resultJournalDigest
        case result, resultReceipt, failureJournalDigest, failure, failureReceipt, integrity
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(object.keys) == Set(CodingKeys.allCases.map(\.rawValue))
        else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        try value.validate()
        return value
    }

    func encoded() throws -> Data {
        let object = try object(integrity: integrity)
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func journalDigest() throws -> String {
        try Self.digest(
            offer: offer, phase: phase, outputChunk: outputChunk, outputReceipt: outputReceipt,
            resultJournalDigest: resultJournalDigest, result: result, resultReceipt: resultReceipt,
            failureJournalDigest: failureJournalDigest, failure: failure,
            failureReceipt: failureReceipt
        )
    }

    func validate() throws {
        let expectedIntegrity = try journalDigest()
        guard schema == Self.schemaID, version == 1,
              integrity == expectedIntegrity,
              ["received", "output-pending", "output-delivered", "result-pending", "completed", "failure-pending", "failed"].contains(phase)
        else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        let command = try decodeCommandOfferV1(offer)
        if let outputChunk {
            let chunk = try decodeOperationOutputChunkV1(outputChunk)
            guard chunk.operationId == command.operationId,
                  chunk.deliveryAttemptId == command.deliveryAttemptId,
                  chunk.offerDigest == command.offerDigest,
                  chunk.ordinal == 0
            else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        }
        if let outputReceipt {
            guard let outputChunk else { throw HomebrewReadOnlyCommandJournalError.corrupt }
            let chunk = try decodeOperationOutputChunkV1(outputChunk)
            let receipt = try decodeOperationOutputChunkReceiptV1(outputReceipt)
            guard receipt.operationId == chunk.operationId,
                  receipt.deliveryAttemptId == chunk.deliveryAttemptId,
                  receipt.offerDigest == chunk.offerDigest,
                  receipt.ordinal == chunk.ordinal,
                  receipt.payloadDigest == chunk.payloadDigest
            else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        }
        if let result {
            guard let resultJournalDigest, let outputChunk, outputReceipt != nil else {
                throw HomebrewReadOnlyCommandJournalError.corrupt
            }
            let value = try decodeCommandResultV1(result)
            let chunk = try decodeOperationOutputChunkV1(outputChunk)
            guard value.operationId == command.operationId,
                  value.deliveryAttemptId == command.deliveryAttemptId,
                  value.offerDigest == command.offerDigest,
                  value.journalDigest == resultJournalDigest,
                  verifyOperationOutputManifestV1(
                    value.outputManifest, chunks: [chunk], expectedOperationId: command.operationId,
                    expectedDeliveryAttemptId: command.deliveryAttemptId, expectedOfferDigest: command.offerDigest
                  )
            else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        } else if resultJournalDigest != nil || resultReceipt != nil {
            throw HomebrewReadOnlyCommandJournalError.corrupt
        }
        if let resultReceipt {
            guard let result else { throw HomebrewReadOnlyCommandJournalError.corrupt }
            let value = try decodeCommandResultV1(result)
            let receipt = try decodeCommandResultReceiptV1(resultReceipt)
            let manifestDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                try hashOperationV1(.outputManifest(value.outputManifest))
            )
            guard receipt.operationId == value.operationId,
                  receipt.deliveryAttemptId == value.deliveryAttemptId,
                  receipt.offerDigest == value.offerDigest,
                  receipt.outputManifestDigest == manifestDigest
            else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        }
        if let failure {
            guard let failureJournalDigest else { throw HomebrewReadOnlyCommandJournalError.corrupt }
            let value = try decodeOperationFailureRequestV1(failure)
            guard value.operationId == command.operationId,
                  value.deliveryAttemptId == command.deliveryAttemptId,
                  value.offerDigest == command.offerDigest,
                  value.journalDigest == failureJournalDigest
            else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        } else if failureJournalDigest != nil || failureReceipt != nil {
            throw HomebrewReadOnlyCommandJournalError.corrupt
        }
        if let failureReceipt {
            guard let failure else { throw HomebrewReadOnlyCommandJournalError.corrupt }
            let request = try decodeOperationFailureRequestV1(failure)
            let receipt = try decodeOperationFailureReceiptV1(failureReceipt)
            guard receipt.operationId == request.operationId,
                  receipt.deliveryAttemptId == request.deliveryAttemptId,
                  receipt.offerDigest == request.offerDigest,
                  receipt.journalDigest == request.journalDigest,
                  receipt.stage == request.stage,
                  receipt.failureReason == request.failureReason
            else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        }
        switch phase {
        case "received":
            guard outputChunk == nil, result == nil, failure == nil else {
                throw HomebrewReadOnlyCommandJournalError.corrupt
            }
        case "output-pending":
            guard outputChunk != nil, outputReceipt == nil, result == nil, failure == nil else {
                throw HomebrewReadOnlyCommandJournalError.corrupt
            }
        case "output-delivered":
            guard outputChunk != nil, outputReceipt != nil, result == nil, failure == nil else {
                throw HomebrewReadOnlyCommandJournalError.corrupt
            }
        case "result-pending":
            guard outputReceipt != nil, result != nil, resultReceipt == nil, failure == nil else {
                throw HomebrewReadOnlyCommandJournalError.corrupt
            }
        case "completed":
            guard resultReceipt != nil, failure == nil else {
                throw HomebrewReadOnlyCommandJournalError.corrupt
            }
        case "failure-pending":
            guard failure != nil, failureReceipt == nil, result == nil else {
                throw HomebrewReadOnlyCommandJournalError.corrupt
            }
        case "failed":
            guard failureReceipt != nil, result == nil else {
                throw HomebrewReadOnlyCommandJournalError.corrupt
            }
        default:
            throw HomebrewReadOnlyCommandJournalError.corrupt
        }
    }

    private static func digest(
        offer: Data, phase: String, outputChunk: Data?, outputReceipt: Data?,
        resultJournalDigest: String?, result: Data?, resultReceipt: Data?,
        failureJournalDigest: String?, failure: Data?, failureReceipt: Data?
    ) throws -> String {
        var object: [String: Any] = [:]
        object["schema"] = schemaID
        object["version"] = 1
        object["offer"] = offer.base64EncodedString()
        object["phase"] = phase
        object["outputChunk"] = outputChunk?.base64EncodedString() ?? NSNull()
        object["outputReceipt"] = outputReceipt?.base64EncodedString() ?? NSNull()
        object["resultJournalDigest"] = resultJournalDigest ?? NSNull()
        object["result"] = result?.base64EncodedString() ?? NSNull()
        object["resultReceipt"] = resultReceipt?.base64EncodedString() ?? NSNull()
        object["failureJournalDigest"] = failureJournalDigest ?? NSNull()
        object["failure"] = failure?.base64EncodedString() ?? NSNull()
        object["failureReceipt"] = failureReceipt?.base64EncodedString() ?? NSNull()
        let value = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: value)))
    }

    private func object(integrity: String) throws -> [String: Any] {
        [
            "schema": schema, "version": version, "offer": offer.base64EncodedString(), "phase": phase,
            "outputChunk": outputChunk?.base64EncodedString() ?? NSNull(),
            "outputReceipt": outputReceipt?.base64EncodedString() ?? NSNull(),
            "resultJournalDigest": resultJournalDigest ?? NSNull(),
            "result": result?.base64EncodedString() ?? NSNull(),
            "resultReceipt": resultReceipt?.base64EncodedString() ?? NSNull(),
            "failureJournalDigest": failureJournalDigest ?? NSNull(),
            "failure": failure?.base64EncodedString() ?? NSNull(),
            "failureReceipt": failureReceipt?.base64EncodedString() ?? NSNull(),
            "integrity": integrity,
        ]
    }
}

// Mirrors the service-account-owned atomic-store pattern used by the daemon.
// Keeping the journal in its own file makes removing this v1 command feature
// reversible and prevents command evidence from changing mutation recovery.
package final class DarwinHomebrewReadOnlyCommandJournal: @unchecked Sendable {
    private let directory: URL
    private let url: URL
    private let ownerUID: uid_t
    private let closeWriter: @Sendable (Int32) -> Int32
    private let lock = NSLock()
    let refusals: HomebrewReportRefusals

    package init(reportGivenUp: @escaping @Sendable () -> Void = {}) {
        directory = URL(filePath: "/private/var/db/brewmdm", directoryHint: .isDirectory)
        url = directory.appending(path: "homebrew-read-only-command.v1")
        ownerUID = getuid()
        closeWriter = { Darwin.close($0) }
        refusals = HomebrewReportRefusals(
            directory: directory, name: "homebrew-read-only-command.given-up", onGiveUp: reportGivenUp
        )
    }

    package init(
        testDirectory: String,
        closeWriter: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }
    ) {
        self.closeWriter = closeWriter
        directory = URL(filePath: testDirectory, directoryHint: .isDirectory)
        url = directory.appending(path: "homebrew-read-only-command.v1")
        ownerUID = getuid()
        refusals = HomebrewReportRefusals(
            directory: directory, name: "homebrew-read-only-command.given-up", onGiveUp: {}
        )
        _ = chmod(directory.path, S_IRWXU)
    }

    fileprivate func read() throws -> HomebrewReadOnlyCommandJournalEnvelope? {
        try lock.withLock {
            try ensureDirectory()
            guard let bytes = try readFileIfPresent() else { return nil }
            return try HomebrewReadOnlyCommandJournalEnvelope.decode(bytes)
        }
    }

    fileprivate func write(_ value: HomebrewReadOnlyCommandJournalEnvelope) throws {
        try lock.withLock {
            try value.validate()
            try ensureDirectory()
            let bytes = try value.encoded()
            guard bytes.count <= Int(OperationTransportLimitsV1.messageIngressBytes) * 8 else {
                throw HomebrewReadOnlyCommandJournalError.unavailable
            }
            let temporary = directory.appending(path: ".homebrew-read-only-command.\(UUID().uuidString).tmp")
            let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw HomebrewReadOnlyCommandJournalError.unavailable }
            var renamed = false
            var descriptorOpen = true
            defer {
                if descriptorOpen { _ = closeWriter(descriptor) }
                if !renamed { _ = unlink(temporary.path) }
            }
            try bytes.withUnsafeBytes { buffer in
                guard var pointer = buffer.baseAddress else { return }
                var remaining = buffer.count
                while remaining > 0 {
                    let written = Darwin.write(descriptor, pointer, remaining)
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { throw HomebrewReadOnlyCommandJournalError.unavailable }
                    remaining -= written
                    pointer = pointer.advanced(by: written)
                }
            }
            guard fsync(descriptor) == 0 else { throw HomebrewReadOnlyCommandJournalError.unavailable }
            // The descriptor number can be reused immediately, even when close reports an error.
            descriptorOpen = false
            guard closeWriter(descriptor) == 0,
                  rename(temporary.path, url.path) == 0
            else { throw HomebrewReadOnlyCommandJournalError.unavailable }
            renamed = true
        }
    }

    private func ensureDirectory() throws {
        var status = stat()
        if lstat(directory.path, &status) != 0 {
            guard errno == ENOENT, mkdir(directory.path, S_IRWXU) == 0 else {
                throw HomebrewReadOnlyCommandJournalError.unavailable
            }
            guard lstat(directory.path, &status) == 0 else {
                throw HomebrewReadOnlyCommandJournalError.unavailable
            }
        }
        guard (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == ownerUID, (status.st_mode & 0o7777) == S_IRWXU
        else { throw HomebrewReadOnlyCommandJournalError.unavailable }
    }

    private func readFileIfPresent() throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        if descriptor < 0 {
            guard errno == ENOENT else { throw HomebrewReadOnlyCommandJournalError.unavailable }
            return nil
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == ownerUID, status.st_nlink == 1,
              (status.st_mode & 0o7777) == (S_IRUSR | S_IWUSR), status.st_size >= 0,
              status.st_size <= off_t(Int(OperationTransportLimitsV1.messageIngressBytes) * 8)
        else { throw HomebrewReadOnlyCommandJournalError.unavailable }
        var data = Data(count: Int(status.st_size))
        var offset = 0
        try data.withUnsafeMutableBytes { buffer in
            while offset < buffer.count {
                let readCount = Darwin.read(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if readCount < 0, errno == EINTR { continue }
                guard readCount > 0 else { throw HomebrewReadOnlyCommandJournalError.unavailable }
                offset += readCount
            }
        }
        return data
    }
}

package final class HomebrewReadOnlyCommandWorker: HomebrewRemoteCommandWorkerRunning, @unchecked Sendable {
    private let journal: DarwinHomebrewReadOnlyCommandJournal
    private let client: HomebrewRemoteOperationClient
    private let executor: any HomebrewReadOnlyCommandExecuting
    private let now: @Sendable () -> UInt64
    // The run whose report is not yet accepted. A new attempt of the same command
    // reports it instead of running brew again.
    private let unreported = OSAllocatedUnfairLock<UnreportedRun?>(initialState: nil)

    private struct UnreportedRun: Sendable {
        let operationID: String
        let requestDigest: String
        let execution: HomebrewReadOnlyCommandExecution
    }

    package init(
        journal: DarwinHomebrewReadOnlyCommandJournal,
        client: HomebrewRemoteOperationClient,
        executor: any HomebrewReadOnlyCommandExecuting = MacOSHomebrewReadOnlyCommandExecutor(),
        now: @escaping @Sendable () -> UInt64
    ) {
        self.journal = journal
        self.client = client
        self.executor = executor
        self.now = now
    }

    package func hasGivenUp(_ offer: CommandOfferV1) -> Bool {
        journal.refusals.isGivenUp(offer.deliveryAttemptId)
    }

    package func drain() async -> Bool {
        do {
            guard let envelope = try journal.read() else { return true }
            let attempt = try decodeCommandOfferV1(envelope.offer).deliveryAttemptId
            guard !journal.refusals.isGivenUp(attempt) else { return true }
            do {
                return try await deliver(envelope)
            } catch HomebrewRemoteOperationClientError.refused {
                guard journal.refusals.refused(attempt, at: now()) else { return false }
                journal.refusals.giveUp(attempt)
                return true
            }
        } catch { return false }
    }

    private func deliver(_ envelope: HomebrewReadOnlyCommandJournalEnvelope) async throws -> Bool {
        switch envelope.phase {
        case "output-pending":
            let chunk = try required(envelope.outputChunk)
            let receipt = try await client.sendCommandOutputChunk(chunkBytes: chunk)
            journal.refusals.delivered()
            try journal.write(try updated(envelope, phase: "output-delivered", outputReceipt: try bytes(receipt)))
            return true
        case "result-pending":
            let result = try required(envelope.result)
            let receipt = try await client.sendCommandResult(resultBytes: result)
            journal.refusals.delivered()
            try journal.write(try updated(envelope, phase: "completed", resultReceipt: try bytes(receipt)))
            unreported.withLock { $0 = nil }
            return true
        case "failure-pending":
            let failure = try required(envelope.failure)
            let receipt = try await client.sendCommandFailure(requestBytes: failure)
            journal.refusals.delivered()
            try journal.write(try updated(envelope, phase: "failed", failureReceipt: try bytes(receipt)))
            return true
        case "received", "output-delivered", "completed", "failed":
            // A crash after the output receipt but before result
            // construction must allow the sole poller to fetch the same
            // still-leased offer. run(_:) then starts a fresh journal
            // generation and re-executes the read-only command rather than
            // fabricating a missing exit status.
            return true
        default:
            return false
        }
    }

    package func run(_ offer: CommandOfferV1) async -> Bool {
        guard !hasGivenUp(offer) else { return false }
        do {
            var envelope = try persist(offer)
            if envelope.phase == "output-delivered" {
                // The output receipt survived a crash but the exit status did
                // not. Re-running this closed, non-mutating command produces
                // a fresh journal generation rather than fabricating a result.
                envelope = try HomebrewReadOnlyCommandJournalEnvelope(
                    offer: try bytes(offer), phase: "received"
                )
                try journal.write(envelope)
            } else if envelope.phase != "received" {
                return await drain()
            }
            let command: HomebrewReadOnlyCommand
            do {
                command = try HomebrewReadOnlyCommand(offer: offer)
            } catch {
                try persistFailure(&envelope, stage: "prelaunch", reason: "policy-changed")
                return await drain()
            }
            let execution = await execution(of: command, for: offer)
            guard execution.exitStatus != nil else {
                try persistFailure(
                    &envelope, stage: "post-start",
                    reason: "report-construction-or-reservation-unavailable"
                )
                return await drain()
            }
            let output = try HomebrewReadOnlyCommandResultBuilder.output(offer: offer, execution: execution)
            envelope = try updated(envelope, phase: "output-pending", outputChunk: try bytes(output.chunk))
            try journal.write(envelope)
            guard await drain(), let afterOutput = try journal.read(), afterOutput.phase == "output-delivered" else {
                return false
            }
            let digest = try afterOutput.journalDigest()
            let result = try HomebrewReadOnlyCommandResultBuilder.make(
                offer: offer, journalDigest: digest, execution: execution, completedAt: now()
            )
            let pending = try updated(
                afterOutput, phase: "result-pending", resultJournalDigest: digest, result: try bytes(result)
            )
            try journal.write(pending)
            return await drain()
        } catch { return false }
    }

    private func execution(
        of command: HomebrewReadOnlyCommand, for offer: CommandOfferV1
    ) async -> HomebrewReadOnlyCommandExecution {
        if let kept = unreported.withLock({ $0 }),
           kept.operationID == offer.operationId, kept.requestDigest == offer.requestDigest {
            return kept.execution
        }
        let execution = await executor.executeCapturing(command)
        if execution.exitStatus != nil {
            unreported.withLock {
                $0 = UnreportedRun(
                    operationID: offer.operationId, requestDigest: offer.requestDigest, execution: execution
                )
            }
        }
        return execution
    }

    private func persist(_ offer: CommandOfferV1) throws -> HomebrewReadOnlyCommandJournalEnvelope {
        let offerBytes = try bytes(offer)
        if let existing = try journal.read() {
            let prior = try decodeCommandOfferV1(existing.offer)
            if prior == offer { return existing }
            // The server offers another attempt or command only when it no longer
            // waits for this journal. A report still to be sent is kept until the
            // server has refused it for good.
            guard ["received", "output-delivered", "completed", "failed"].contains(existing.phase)
                || journal.refusals.isGivenUp(prior.deliveryAttemptId)
            else {
                throw HomebrewReadOnlyCommandJournalError.conflict
            }
        }
        let received = try HomebrewReadOnlyCommandJournalEnvelope(offer: offerBytes, phase: "received")
        try journal.write(received)
        return received
    }

    private func persistFailure(
        _ envelope: inout HomebrewReadOnlyCommandJournalEnvelope, stage: String, reason: String
    ) throws {
        let digest = try envelope.journalDigest()
        let offer = try decodeCommandOfferV1(envelope.offer)
        let body = try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_failure_request,
            "protocolVersion": 1,
            "operationId": offer.operationId,
            "deliveryAttemptId": offer.deliveryAttemptId,
            "offerDigest": offer.offerDigest,
            "journalDigest": digest,
            "stage": stage,
            "failureReason": reason,
            "failedAt": now(),
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        _ = try decodeOperationFailureRequestV1(body)
        envelope = try updated(
            envelope, phase: "failure-pending", failureJournalDigest: digest, failure: body
        )
        try journal.write(envelope)
    }

    private func updated(
        _ envelope: HomebrewReadOnlyCommandJournalEnvelope,
        phase: String,
        outputChunk: Data? = nil,
        outputReceipt: Data? = nil,
        resultJournalDigest: String? = nil,
        result: Data? = nil,
        resultReceipt: Data? = nil,
        failureJournalDigest: String? = nil,
        failure: Data? = nil,
        failureReceipt: Data? = nil
    ) throws -> HomebrewReadOnlyCommandJournalEnvelope {
        try HomebrewReadOnlyCommandJournalEnvelope(
            offer: envelope.offer, phase: phase,
            outputChunk: outputChunk ?? envelope.outputChunk,
            outputReceipt: outputReceipt ?? envelope.outputReceipt,
            resultJournalDigest: resultJournalDigest ?? envelope.resultJournalDigest,
            result: result ?? envelope.result,
            resultReceipt: resultReceipt ?? envelope.resultReceipt,
            failureJournalDigest: failureJournalDigest ?? envelope.failureJournalDigest,
            failure: failure ?? envelope.failure,
            failureReceipt: failureReceipt ?? envelope.failureReceipt
        )
    }

    private func bytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func required<T>(_ value: T?) throws -> T {
        guard let value else { throw HomebrewReadOnlyCommandJournalError.corrupt }
        return value
    }
}
