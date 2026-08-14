import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

// This journal is intentionally separate from JournalEnvelopeV1.  A public tap
// is authorised by TapOperationOfferV1, not by the package offer vocabulary.
package enum TapOperationJournalState: String, Codable, CaseIterable, Sendable {
    case offerReceived = "offer-received"
    case acknowledgementPending = "ack-pending"
    case acknowledged
    case startPending = "start-pending"
    case startAuthorized = "start-authorized"
    case launchIntent = "launch-intent"
    case executed
    case resultPending = "result-pending"
    case failurePending = "failure-pending"
    case completed
}

package enum TapOperationJournalError: Error, Equatable, Sendable {
    case corrupt
    case conflict
    case unavailable
}

package enum TapAttemptBoundary: String, Sendable, CaseIterable {
    case journalWrite = "journal-write", journalFileFsync = "journal-file-fsync"
    case journalRename = "journal-rename", journalDirectoryFsync = "journal-directory-fsync"
    case networkAck = "network-ack", networkStart = "network-start", networkFailure = "network-failure", networkResult = "network-result"
    case containmentPrepare = "containment-prepare", containmentReport = "containment-report", containmentDelivery = "containment-delivery", latchClear = "latch-clear"
    case latchRetain = "latch-retain", latchReplace = "latch-replace"
    case launchIntent = "launch-intent", mutationLaunch = "mutation-launch", journalRetire = "journal-retire", policyConvergence = "policy-convergence"
}

package enum TapAttemptBoundaryPhase: String, Sendable { case will, did }

package enum TapAttemptBoundaryInterruption: Error, Sendable { case injected }

package struct TapAttemptBoundaryEvent: Equatable, Sendable {
    package let operationID: String
    package let deliveryAttemptID: String
    package let sequence: UInt64
    package let boundary: TapAttemptBoundary
    package let phase: TapAttemptBoundaryPhase
}

package protocol TapAttemptEventRecording: Sendable {
    func record(operationID: String, deliveryAttemptID: String, boundary: TapAttemptBoundary, phase: TapAttemptBoundaryPhase) throws
}

package struct NoTapAttemptEventRecorder: TapAttemptEventRecording {
    package init() {}
    package func record(operationID: String, deliveryAttemptID: String, boundary: TapAttemptBoundary, phase: TapAttemptBoundaryPhase) throws {}
}

// Every byte which can cross a network or mutation boundary is retained exactly
// as received or sent.  `integrity` covers every optional field, so a partial
// record cannot be interpreted as authority to advance.
package struct TapOperationJournalRecord: Codable, Equatable, Sendable {
    package let state: TapOperationJournalState
    package let offer: Data
    // This is deliberately distinct from `integrity`: it commits only the
    // immutable delivery attempt and the exact authenticated offer bytes.
    package let custodyDigest: String
    package let acknowledgementRequest: Data?
    package let acknowledgementReceipt: Data?
    package let startRequest: Data?
    package let startReceipt: Data?
    package let fixedPlanBytes: Data?
    package let savedStartPreState: Data?
    package let launchIntentReport: Data?
    package let result: Data?
    package let resultReceipt: Data?
    package let failure: Data?
    package let failureReceipt: Data?
    package let integrity: Data

    package init(
        state: TapOperationJournalState,
        offer: Data,
        acknowledgementRequest: Data? = nil,
        acknowledgementReceipt: Data? = nil,
        startRequest: Data? = nil,
        startReceipt: Data? = nil,
        fixedPlanBytes: Data? = nil,
        savedStartPreState: Data? = nil,
        launchIntentReport: Data? = nil,
        result: Data? = nil,
        resultReceipt: Data? = nil,
        failure: Data? = nil,
        failureReceipt: Data? = nil,
        custodyDigest: String? = nil
    ) throws {
        self.state = state
        self.offer = offer
        self.custodyDigest = try custodyDigest ?? Self.makeCustodyDigest(offer: offer)
        self.acknowledgementRequest = acknowledgementRequest
        self.acknowledgementReceipt = acknowledgementReceipt
        self.startRequest = startRequest
        self.startReceipt = startReceipt
        self.fixedPlanBytes = fixedPlanBytes
        self.savedStartPreState = savedStartPreState
        self.launchIntentReport = launchIntentReport
        self.result = result
        self.resultReceipt = resultReceipt
        self.failure = failure
        self.failureReceipt = failureReceipt
        integrity = try Self.makeIntegrity(
            state: state, offer: offer, custodyDigest: self.custodyDigest, acknowledgementRequest: acknowledgementRequest,
            acknowledgementReceipt: acknowledgementReceipt, startRequest: startRequest, fixedPlanBytes: fixedPlanBytes, savedStartPreState: savedStartPreState,
            startReceipt: startReceipt, launchIntentReport: launchIntentReport, result: result,
            resultReceipt: resultReceipt, failure: failure, failureReceipt: failureReceipt
        )
        try validate()
    }

    package func validate() throws {
        _ = try decodeTapOperationOfferV1(offer)
        let expectedIntegrity = try Self.makeIntegrity(
            state: state, offer: offer, custodyDigest: custodyDigest, acknowledgementRequest: acknowledgementRequest,
            acknowledgementReceipt: acknowledgementReceipt, startRequest: startRequest, fixedPlanBytes: fixedPlanBytes, savedStartPreState: savedStartPreState,
            startReceipt: startReceipt, launchIntentReport: launchIntentReport, result: result,
            resultReceipt: resultReceipt, failure: failure, failureReceipt: failureReceipt
        )
        guard integrity == expectedIntegrity else { throw TapOperationJournalError.corrupt }
        switch state {
        case .offerReceived:
            guard acknowledgementRequest == nil, acknowledgementReceipt == nil,
                  startRequest == nil, startReceipt == nil, launchIntentReport == nil,
                  result == nil, resultReceipt == nil, failure == nil, failureReceipt == nil
            else { throw TapOperationJournalError.corrupt }
        case .acknowledgementPending:
            guard acknowledgementRequest != nil, acknowledgementReceipt == nil else {
                throw TapOperationJournalError.corrupt
            }
        case .acknowledged:
            guard acknowledgementRequest != nil, acknowledgementReceipt != nil else {
                throw TapOperationJournalError.corrupt
            }
        case .startPending:
            guard acknowledgementReceipt != nil, startRequest != nil, fixedPlanBytes != nil, savedStartPreState != nil, startReceipt == nil else {
                throw TapOperationJournalError.corrupt
            }
        case .startAuthorized:
            guard startReceipt != nil, fixedPlanBytes != nil, savedStartPreState != nil, launchIntentReport == nil else {
                throw TapOperationJournalError.corrupt
            }
        case .launchIntent:
            guard startReceipt != nil, launchIntentReport != nil, result == nil else {
                throw TapOperationJournalError.corrupt
            }
        case .executed:
            guard launchIntentReport != nil, result == nil, resultReceipt == nil else {
                throw TapOperationJournalError.corrupt
            }
        case .resultPending:
            guard launchIntentReport != nil, result != nil, resultReceipt == nil else {
                throw TapOperationJournalError.corrupt
            }
        case .failurePending:
            guard failure != nil, failureReceipt == nil else {
                throw TapOperationJournalError.corrupt
            }
        case .completed:
            guard resultReceipt != nil || failureReceipt != nil else {
                throw TapOperationJournalError.corrupt
            }
        }
    }

    private static func makeIntegrity(
        state: TapOperationJournalState, offer: Data, custodyDigest: String, acknowledgementRequest: Data?,
        acknowledgementReceipt: Data?, startRequest: Data?, fixedPlanBytes: Data?, savedStartPreState: Data?, startReceipt: Data?,
        launchIntentReport: Data?, result: Data?, resultReceipt: Data?, failure: Data?,
        failureReceipt: Data?
    ) throws -> Data {
        struct Unsigned: Codable {
            let state: TapOperationJournalState; let offer: Data; let custodyDigest: String; let acknowledgementRequest: Data?
            let acknowledgementReceipt: Data?; let startRequest: Data?; let fixedPlanBytes: Data?; let savedStartPreState: Data?; let startReceipt: Data?
            let launchIntentReport: Data?; let result: Data?; let resultReceipt: Data?
            let failure: Data?; let failureReceipt: Data?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data(SHA256.hash(data: try encoder.encode(Unsigned(
            state: state, offer: offer, custodyDigest: custodyDigest, acknowledgementRequest: acknowledgementRequest,
            acknowledgementReceipt: acknowledgementReceipt, startRequest: startRequest, fixedPlanBytes: fixedPlanBytes, savedStartPreState: savedStartPreState,
            startReceipt: startReceipt, launchIntentReport: launchIntentReport, result: result,
            resultReceipt: resultReceipt, failure: failure, failureReceipt: failureReceipt
        ))))
    }

    private static func makeCustodyDigest(offer exactOfferBytes: Data) throws -> String {
        let offer = try decodeTapOperationOfferV1(exactOfferBytes)
        var bytes = Data()
        for frame in [Data("brewmdm.tap-attempt-custody".utf8), Data([0x01]),
                      Data(offer.deliveryAttemptId.utf8), exactOfferBytes] {
            guard frame.count <= Int(UInt16.max) else { throw TapOperationJournalError.corrupt }
            var length = UInt16(frame.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(frame)
        }
        return DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: bytes)))
    }
}

// Implementations must perform write -> file fsync -> atomic rename -> directory
// fsync before returning.  The journal never calls a network or launch closure
// until this method has returned successfully.
package protocol TapOperationJournalPersisting: Sendable {
    func read() throws -> TapOperationJournalRecord?
    func replaceDurably(_ record: TapOperationJournalRecord, recorder: any TapAttemptEventRecording) throws
    func retireDurably(_ record: TapOperationJournalRecord, recorder: any TapAttemptEventRecording) throws
}

// The production store follows the policy trust-store/operation-journal atomic
// replacement discipline.  The directory fsync is deliberately part of the
// method contract, not a best-effort cleanup after the caller has moved on.
package final class DarwinTapOperationJournal: TapOperationJournalPersisting, @unchecked Sendable {
    private let directory: URL
    private let url: URL
    private let ownerUID: uid_t
    private let lock = NSLock()

    package init() {
        directory = URL(filePath: "/private/var/db/brewmdm", directoryHint: .isDirectory)
        url = directory.appending(path: "tap-operation.v1")
        ownerUID = getuid()
    }

    package init(testDirectory: String) {
        directory = URL(filePath: testDirectory, directoryHint: .isDirectory)
        url = directory.appending(path: "tap-operation.v1")
        ownerUID = getuid()
        _ = chmod(directory.path, S_IRWXU)
    }

    package func read() throws -> TapOperationJournalRecord? {
        try lock.withLock {
            try verifyDirectory()
            guard let bytes = try readFileIfPresent() else { return nil }
            guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            else { throw TapOperationJournalError.corrupt }
            let keys = Set(object.keys)
            let allowedKeys: Set<String> = [
                "state", "offer", "custodyDigest", "acknowledgementRequest",
                "acknowledgementReceipt", "startRequest", "startReceipt",
                "fixedPlanBytes", "savedStartPreState", "launchIntentReport",
                "result", "resultReceipt", "failure", "failureReceipt", "integrity",
            ]
            guard keys.isSubset(of: allowedKeys),
                  ["state", "offer", "custodyDigest", "integrity"].allSatisfy(keys.contains)
            else { throw TapOperationJournalError.corrupt }
            let record = try JSONDecoder().decode(TapOperationJournalRecord.self, from: bytes)
            try record.validate()
            return record
        }
    }

    package func replaceDurably(_ record: TapOperationJournalRecord, recorder: any TapAttemptEventRecording) throws {
        try lock.withLock {
            try record.validate()
            try ensureDirectory()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let offer = try decodeTapOperationOfferV1(record.offer)
            try atomicReplace(try encoder.encode(record), offer: offer, recorder: recorder)
        }
    }

    package func retireDurably(_ record: TapOperationJournalRecord, recorder: any TapAttemptEventRecording) throws {
        try lock.withLock {
            try verifyDirectory()
            let offer = try decodeTapOperationOfferV1(record.offer)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalRetire, phase: .will)
            guard unlink(url.path) == 0 || errno == ENOENT else { throw TapOperationJournalError.unavailable }
            let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard directoryFD >= 0 else { throw TapOperationJournalError.unavailable }
            defer { _ = close(directoryFD) }
            guard fsync(directoryFD) == 0 else { throw TapOperationJournalError.unavailable }
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalRetire, phase: .did)
        }
    }

    private func ensureDirectory() throws {
        var status = stat()
        if lstat(directory.path, &status) == 0 { return try verifyDirectory(status) }
        guard errno == ENOENT, mkdir(directory.path, S_IRWXU) == 0 else {
            throw TapOperationJournalError.unavailable
        }
        try verifyDirectory()
    }

    private func verifyDirectory() throws {
        var status = stat()
        guard lstat(directory.path, &status) == 0 else { throw TapOperationJournalError.unavailable }
        try verifyDirectory(status)
    }

    private func verifyDirectory(_ status: stat) throws {
        guard (status.st_mode & S_IFMT) == S_IFDIR, status.st_uid == ownerUID,
              (status.st_mode & 0o7777) == S_IRWXU else { throw TapOperationJournalError.unavailable }
    }

    private func readFileIfPresent() throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else {
            guard errno == ENOENT else { throw TapOperationJournalError.unavailable }
            return nil
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == ownerUID, status.st_nlink == 1,
              (status.st_mode & 0o7777) == (S_IRUSR | S_IWUSR), status.st_size >= 0,
              status.st_size <= 1_048_576 else { throw TapOperationJournalError.unavailable }
        var bytes = Data(count: Int(status.st_size))
        try bytes.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.read(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw TapOperationJournalError.unavailable }
                offset += count
            }
        }
        return bytes
    }

    private func atomicReplace(_ bytes: Data, offer: TapOperationOfferV1, recorder: any TapAttemptEventRecording) throws {
        let temporary = directory.appending(path: ".tap-operation.\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw TapOperationJournalError.unavailable }
        var renamed = false
        defer { _ = close(fd); if !renamed { _ = unlink(temporary.path) } }
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalWrite, phase: .will)
        try bytes.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let count = Darwin.write(fd, pointer, remaining)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw TapOperationJournalError.unavailable }
                pointer = pointer.advanced(by: count); remaining -= count
            }
        }
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalWrite, phase: .did)
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalFileFsync, phase: .will)
        guard fsync(fd) == 0 else {
            throw TapOperationJournalError.unavailable
        }
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalFileFsync, phase: .did)
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalRename, phase: .will)
        guard rename(temporary.path, url.path) == 0 else { throw TapOperationJournalError.unavailable }
        renamed = true
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalRename, phase: .did)
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw TapOperationJournalError.unavailable }
        defer { _ = close(directoryFD) }
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalDirectoryFsync, phase: .will)
        guard fsync(directoryFD) == 0 else { throw TapOperationJournalError.unavailable }
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId, boundary: .journalDirectoryFsync, phase: .did)
    }
}

package struct TapOperationJournal: Sendable {
    private let store: any TapOperationJournalPersisting
    private let recorder: any TapAttemptEventRecording

    package init(store: any TapOperationJournalPersisting, recorder: any TapAttemptEventRecording = NoTapAttemptEventRecorder()) { self.store = store; self.recorder = recorder }

    package func receive(_ exactOfferBytes: Data) throws -> TapOperationJournalRecord {
        let offer = try decodeTapOperationOfferV1(exactOfferBytes)
        if let existing = try store.read() {
            try existing.validate()
            guard existing.offer == exactOfferBytes else { throw TapOperationJournalError.conflict }
            return existing
        }
        let record = try TapOperationJournalRecord(state: .offerReceived, offer: exactOfferBytes)
        try store.replaceDurably(record, recorder: recorder)
        // Force the decoder/digest validation before returning custody.
        guard try decodeTapOperationOfferV1(record.offer) == offer else {
            throw TapOperationJournalError.corrupt
        }
        return record
    }

    package func replace(_ record: TapOperationJournalRecord) throws {
        try record.validate()
        try store.replaceDurably(record, recorder: recorder)
    }

    package func recover() throws -> TapOperationJournalRecord? {
        guard let record = try store.read() else { return nil }
        try record.validate()
        // A launch intent is irreversible: recovery may report/replay but never
        // converts it back into launch authority.
        return record
    }

    package func retire(_ record: TapOperationJournalRecord) throws { try store.retireDurably(record, recorder: recorder) }

    package func pendingAttemptCoordinates() throws -> (operationID: String, deliveryAttemptID: String)? {
        guard let record = try store.read() else { return nil }
        let offer = try decodeTapOperationOfferV1(record.offer)
        return (offer.operationId, offer.deliveryAttemptId)
    }
}
