import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization

/// The sole durable receipt slot for endpoint-update delivery. It deliberately
/// contains no package, command, or application state.
package enum EndpointUpdateReceiptState: Equatable, Sendable {
    case stagePending(manifestID: String)
    case staged(manifestID: String)
    /// `failure` is nil exactly when the outcome is `applied`. It is optional on
    /// the persisted record rather than required, so a `terminalPending` written
    /// by a build from before the failure vocabulary existed still decodes and
    /// still drains -- the alternative is a wedged receipt slot on any endpoint
    /// that upgrades mid-delivery.
    case terminalPending(
        manifestID: String,
        outcome: EndpointUpdateTerminalOutcomeV1,
        failure: EndpointUpdateFailureV1?
    )
}

package enum EndpointUpdateReceiptJournalError: Error, Equatable, Sendable {
    case invalidManifestID
    case conflict
    case persistence
}

package protocol EndpointUpdateReceiptStoring: Sendable {
    func read() throws -> EndpointUpdateReceiptState?
    func write(_ state: EndpointUpdateReceiptState?) throws
    func compareAndSet(
        expected: EndpointUpdateReceiptState?,
        successor: EndpointUpdateReceiptState?,
        beforeCommit: @Sendable () throws -> Void
    ) throws -> Bool
}

extension EndpointUpdateReceiptStoring {
    package func compareAndSet(
        expected: EndpointUpdateReceiptState?,
        successor: EndpointUpdateReceiptState?
    ) throws -> Bool {
        try compareAndSet(expected: expected, successor: successor, beforeCommit: {})
    }
}

package final class InMemoryEndpointUpdateReceiptStore: EndpointUpdateReceiptStoring, Sendable {
    private let state = Mutex<EndpointUpdateReceiptState?>(nil)

    package init() {}

    package func read() throws -> EndpointUpdateReceiptState? {
        state.withLock { $0 }
    }

    package func write(_ state: EndpointUpdateReceiptState?) throws {
        try validateStoredState(state)
        self.state.withLock { $0 = state }
    }

    package func compareAndSet(
        expected: EndpointUpdateReceiptState?,
        successor: EndpointUpdateReceiptState?,
        beforeCommit: @Sendable () throws -> Void
    ) throws -> Bool {
        try validateStoredState(expected)
        try validateStoredState(successor)
        return try state.withLock { state in
            guard state == expected else { return false }
            try beforeCommit()
            state = successor
            return true
        }
    }
}

/// A serialized coordinator for exactly one endpoint-update receipt sequence:
/// empty -> stage pending -> staged -> terminal pending -> empty. Staging
/// acknowledgement is intentionally separate from applying a package.
package actor EndpointUpdateReceiptJournal<Store: EndpointUpdateReceiptStoring> {
    private let store: Store
    private let client: EndpointUpdateDeliveryClient
    private let terminalCleanup: @Sendable () throws -> Void

    package init(
        store: Store,
        client: EndpointUpdateDeliveryClient,
        terminalCleanup: @escaping @Sendable () throws -> Void = {}
    ) {
        self.store = store
        self.client = client
        self.terminalCleanup = terminalCleanup
    }

    package func current() throws -> EndpointUpdateReceiptState? {
        try store.read()
    }

    package func enqueueStage(manifestID: String) throws {
        try Self.validate(manifestID: manifestID)
        let requested = EndpointUpdateReceiptState.stagePending(manifestID: manifestID)
        if try store.compareAndSet(expected: nil, successor: requested) {
            return
        }
        guard let current = try store.read() else { throw EndpointUpdateReceiptJournalError.conflict }
        guard current.manifestID == manifestID else {
            throw EndpointUpdateReceiptJournalError.conflict
        }
        // A replay never rolls a delivered receipt backwards.
    }

    package func enqueueTerminal(
        manifestID: String,
        outcome: EndpointUpdateTerminalOutcomeV1,
        failure: EndpointUpdateFailureV1?
    ) throws {
        try Self.validate(manifestID: manifestID)
        let requested = EndpointUpdateReceiptState.terminalPending(
            manifestID: manifestID,
            outcome: outcome,
            failure: failure
        )
        if try store.compareAndSet(
            expected: .staged(manifestID: manifestID),
            successor: requested
        ) {
            return
        }
        guard try store.read() == requested else { throw EndpointUpdateReceiptJournalError.conflict }
    }

    package func drain() async throws {
        guard let pending = try store.read() else { return }
        switch pending {
        case .staged:
            return
        case .stagePending(let manifestID):
            try await client.reportStaged(manifestID: manifestID)
            guard try store.compareAndSet(
                expected: pending,
                successor: .staged(manifestID: manifestID)
            ) else {
                throw EndpointUpdateReceiptJournalError.conflict
            }
        case .terminalPending(let manifestID, let outcome, let failure):
            try await client.reportTerminalOutcome(
                manifestID: manifestID,
                outcome: outcome,
                failure: failure
            )
            // Another poll may have delivered this receipt while the request was in flight.
            // Clean up under the receipt lock only while this outcome still owns the slot.
            guard try store.compareAndSet(expected: pending, successor: nil, beforeCommit: terminalCleanup) else {
                throw EndpointUpdateReceiptJournalError.conflict
            }
        }
    }

    fileprivate static func validate(manifestID: String) throws {
        guard EndpointUpdateManifestID.isCanonical(manifestID) else {
            throw EndpointUpdateReceiptJournalError.invalidManifestID
        }
    }
}

private func validateStoredState(_ state: EndpointUpdateReceiptState?) throws {
    guard let state else { return }
    do {
        try EndpointUpdateReceiptJournal<InMemoryEndpointUpdateReceiptStore>.validate(
            manifestID: state.manifestID
        )
        if case .terminalPending(_, let outcome, let failure) = state {
            guard EndpointUpdateTerminalOutcomeV1(rawValue: outcome.rawValue) != nil else {
                throw EndpointUpdateReceiptJournalError.persistence
            }
            // An `applied` carrying a failure reads as attributed when it is
            // not, and the server refuses it, so a record that would only fail
            // on the wire is caught here instead of wedging the slot.
            if outcome == .applied, failure != nil {
                throw EndpointUpdateReceiptJournalError.persistence
            }
        }
    } catch {
        throw EndpointUpdateReceiptJournalError.persistence
    }
}

private extension EndpointUpdateReceiptState {
    var manifestID: String {
        switch self {
        case .stagePending(let manifestID), .staged(let manifestID), .terminalPending(let manifestID, _, _):
            manifestID
        }
    }
}

/// A fixed, service-identity-owned, single-record receipt store. Its JSON codec is
/// closed: unknown fields, malformed identities, and non-canonical phases are
/// rejected rather than recovered or ignored.
package final class DarwinEndpointUpdateReceiptStore: EndpointUpdateReceiptStoring, Sendable {
    private static let recordName = "endpoint-update-receipt-v1.json"
    private static let temporaryName = ".endpoint-update-receipt-v1.json.tmp"
    private static let lockName = ".endpoint-update-receipt-v1.lock"
    private static let processLock = Mutex(())

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t

    package init() {
        directory = "/private/var/db/brewmdm"
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
    }

    package init(testDirectory: String, expectedOwnerID: uid_t, expectedGroupID: gid_t) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
    }

    package func read() throws -> EndpointUpdateReceiptState? {
        try withExclusiveLock { directoryDescriptor in
            let descriptor = openat(
                directoryDescriptor,
                Self.recordName,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT { return nil }
                throw EndpointUpdateReceiptJournalError.persistence
            }
            defer { _ = close(descriptor) }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == expectedOwnerID,
                  status.st_gid == expectedGroupID,
                  (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
                  status.st_nlink == 1,
                  status.st_size > 0,
                  status.st_size <= EndpointUpdateLimitsV1.outerIngressBytes
            else {
                throw EndpointUpdateReceiptJournalError.persistence
            }
            return try decode(try readAll(descriptor, maximumBytes: EndpointUpdateLimitsV1.outerIngressBytes))
        }
    }

    package func write(_ state: EndpointUpdateReceiptState?) throws {
        try validateStoredState(state)
        try withExclusiveLock { directoryDescriptor in
            try writeUnlocked(state, directoryDescriptor: directoryDescriptor)
        }
    }

    package func compareAndSet(
        expected: EndpointUpdateReceiptState?,
        successor: EndpointUpdateReceiptState?,
        beforeCommit: @Sendable () throws -> Void
    ) throws -> Bool {
        try validateStoredState(expected)
        try validateStoredState(successor)
        return try withExclusiveLock { directoryDescriptor in
            guard try readUnlocked(directoryDescriptor: directoryDescriptor) == expected else {
                return false
            }
            try beforeCommit()
            try writeUnlocked(successor, directoryDescriptor: directoryDescriptor)
            return true
        }
    }

    private func withExclusiveLock<Result: Sendable>(
        _ body: @Sendable (Int32) throws -> Result
    ) throws -> Result {
        try Self.processLock.withLock { _ in
            try withExclusiveLockUnlocked(body)
        }
    }

    private func withExclusiveLockUnlocked<Result: Sendable>(
        _ body: @Sendable (Int32) throws -> Result
    ) throws -> Result {
        let directoryDescriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directoryDescriptor >= 0 else { throw EndpointUpdateReceiptJournalError.persistence }
        defer { _ = close(directoryDescriptor) }
        var status = stat()
        guard fstat(directoryDescriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IWGRP | S_IWOTH)) == 0
        else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        var lockDescriptor = openat(
            directoryDescriptor,
            Self.lockName,
            O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        if lockDescriptor >= 0 {
            guard fchown(lockDescriptor, expectedOwnerID, expectedGroupID) == 0,
                  fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0
            else {
                _ = close(lockDescriptor)
                throw EndpointUpdateReceiptJournalError.persistence
            }
        } else if errno == EEXIST {
            lockDescriptor = openat(
                directoryDescriptor,
                Self.lockName,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
        }
        guard lockDescriptor >= 0, try isSafeLockDescriptor(lockDescriptor) else {
            if lockDescriptor >= 0 { _ = close(lockDescriptor) }
            throw EndpointUpdateReceiptJournalError.persistence
        }
        defer { _ = close(lockDescriptor) }
        while flock(lockDescriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw EndpointUpdateReceiptJournalError.persistence }
        }
        defer { _ = flock(lockDescriptor, LOCK_UN) }
        return try body(directoryDescriptor)
    }

    private func writeUnlocked(
        _ state: EndpointUpdateReceiptState?,
        directoryDescriptor: Int32
    ) throws {
        guard let state else {
            let result = unlinkat(directoryDescriptor, Self.recordName, 0)
            guard result == 0 || errno == ENOENT, fsync(directoryDescriptor) == 0 else {
                throw EndpointUpdateReceiptJournalError.persistence
            }
            return
        }
        let encoded = try encode(state)
        guard encoded.count <= EndpointUpdateLimitsV1.outerIngressBytes else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        try removeSafeTemporaryRecord(directoryDescriptor: directoryDescriptor)
        let descriptor = openat(
            directoryDescriptor,
            Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw EndpointUpdateReceiptJournalError.persistence }
        var published = false
        defer {
            _ = close(descriptor)
            if !published { _ = unlinkat(directoryDescriptor, Self.temporaryName, 0) }
        }
        guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
              try isSafeRecord(descriptor)
        else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        try writeAll(encoded, descriptor: descriptor)
        guard fsync(descriptor) == 0,
              renameat(directoryDescriptor, Self.temporaryName, directoryDescriptor, Self.recordName) == 0
        else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        published = true
        guard fsync(directoryDescriptor) == 0,
              try readUnlocked(directoryDescriptor: directoryDescriptor) == state else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
    }

    private func removeSafeTemporaryRecord(directoryDescriptor: Int32) throws {
        let descriptor = openat(
            directoryDescriptor,
            Self.temporaryName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw EndpointUpdateReceiptJournalError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeRecord(descriptor),
              unlinkat(directoryDescriptor, Self.temporaryName, 0) == 0,
              fsync(directoryDescriptor) == 0
        else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
    }

    private func isSafeLockDescriptor(_ descriptor: Int32) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        return (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            && status.st_nlink == 1
            && status.st_size == 0
    }

    private func isSafeRecord(_ descriptor: Int32) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        return (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            && status.st_nlink == 1
    }

    private func readUnlocked(directoryDescriptor: Int32) throws -> EndpointUpdateReceiptState? {
        let descriptor = openat(
            directoryDescriptor,
            Self.recordName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw EndpointUpdateReceiptJournalError.persistence
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              status.st_nlink == 1,
              status.st_size > 0,
              status.st_size <= EndpointUpdateLimitsV1.outerIngressBytes
        else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        return try decode(readAll(descriptor, maximumBytes: EndpointUpdateLimitsV1.outerIngressBytes))
    }

    private func readAll(_ descriptor: Int32, maximumBytes: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(maximumBytes, EndpointUpdateLimitsV1.outerIngressBytes))
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw EndpointUpdateReceiptJournalError.persistence }
            if count == 0 { return data }
            guard data.count <= maximumBytes - count else {
                throw EndpointUpdateReceiptJournalError.persistence
            }
            data.append(buffer, count: count)
        }
    }

    private func writeAll(_ data: Data, descriptor: Int32) throws {
        var offset = 0
        try data.withUnsafeBytes { bytes in
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { throw EndpointUpdateReceiptJournalError.persistence }
                offset += count
            }
        }
    }

    private func encode(_ state: EndpointUpdateReceiptState) throws -> Data {
        let object: [String: Any]
        switch state {
        case .stagePending(let manifestID):
            object = ["phase": "stage-pending", "manifestId": manifestID]
        case .staged(let manifestID):
            object = ["phase": "staged", "manifestId": manifestID]
        case .terminalPending(let manifestID, let outcome, let failure):
            var record: [String: Any] = [
                "phase": "terminal-pending",
                "manifestId": manifestID,
                "outcome": outcome.rawValue,
            ]
            if let failure {
                record["failure"] = ["stage": failure.stage.rawValue, "cause": failure.cause.rawValue]
            }
            object = record
        }
        guard JSONSerialization.isValidJSONObject(object) else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func decode(_ data: Data) throws -> EndpointUpdateReceiptState {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let phase = object["phase"] as? String,
              let manifestID = object["manifestId"] as? String
        else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        try EndpointUpdateReceiptJournal<InMemoryEndpointUpdateReceiptStore>.validate(manifestID: manifestID)
        let state: EndpointUpdateReceiptState
        switch phase {
        case "stage-pending":
            guard Set(object.keys) == ["phase", "manifestId"] else {
                throw EndpointUpdateReceiptJournalError.persistence
            }
            state = .stagePending(manifestID: manifestID)
        case "staged":
            guard Set(object.keys) == ["phase", "manifestId"] else {
                throw EndpointUpdateReceiptJournalError.persistence
            }
            state = .staged(manifestID: manifestID)
        case "terminal-pending":
            // `failure` is accepted as absent so a record written before the
            // failure vocabulary existed still drains rather than wedging the
            // slot on an endpoint that upgraded mid-delivery.
            guard ["phase", "manifestId", "outcome"].allSatisfy(object.keys.contains),
                  Set(object.keys).subtracting(["phase", "manifestId", "outcome"])
                    .isSubset(of: ["failure"]),
                  let rawOutcome = object["outcome"] as? String,
                  let outcome = EndpointUpdateTerminalOutcomeV1(rawValue: rawOutcome)
            else {
                throw EndpointUpdateReceiptJournalError.persistence
            }
            var failure: EndpointUpdateFailureV1?
            if let rawFailure = object["failure"] {
                guard let rawFailure = rawFailure as? [String: Any],
                      Set(rawFailure.keys) == ["stage", "cause"],
                      let rawStage = rawFailure["stage"] as? String,
                      let stage = EndpointUpdateFailureStageV1(rawValue: rawStage),
                      let rawCause = rawFailure["cause"] as? String,
                      let cause = EndpointUpdateFailureCauseV1(rawValue: rawCause)
                else {
                    throw EndpointUpdateReceiptJournalError.persistence
                }
                failure = EndpointUpdateFailureV1(stage: stage, cause: cause)
            }
            state = .terminalPending(manifestID: manifestID, outcome: outcome, failure: failure)
        default:
            throw EndpointUpdateReceiptJournalError.persistence
        }
        guard try encode(state) == data else {
            throw EndpointUpdateReceiptJournalError.persistence
        }
        return state
    }
}
