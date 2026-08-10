import BrewMDMProtocol
import Darwin
import Foundation

package struct EndpointUpdateApplyFailureDrop: Equatable, Sendable {
    package let manifestID: String
    /// Which of the two apply-side terminal failures this was. The apply job is
    /// the only writer and has exactly two sites -- attempts exhausted before
    /// the installer ran, and the installer exiting non-zero on the last
    /// permitted attempt -- so this is never a guess. Until control-plane#57
    /// there was no reason code at all and an admin saw only a count.
    package let cause: EndpointUpdateFailureCauseV1

    package init(manifestID: String, cause: EndpointUpdateFailureCauseV1) {
        self.manifestID = manifestID
        self.cause = cause
    }
}

package protocol EndpointUpdateApplyFailureStoring: Sendable {
    func read() throws -> EndpointUpdateApplyFailureDrop?
    func write(_ drop: EndpointUpdateApplyFailureDrop) throws
    func clear() throws
}

package final class InMemoryEndpointUpdateApplyFailureStore:
    EndpointUpdateApplyFailureStoring,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var drop: EndpointUpdateApplyFailureDrop?

    package init(_ drop: EndpointUpdateApplyFailureDrop? = nil) {
        self.drop = drop
    }

    package func read() throws -> EndpointUpdateApplyFailureDrop? {
        lock.withLock { drop }
    }

    package func write(_ drop: EndpointUpdateApplyFailureDrop) throws {
        lock.withLock { self.drop = drop }
    }

    package func clear() throws {
        lock.withLock { drop = nil }
    }
}

package final class DarwinEndpointUpdateApplyFailureStore:
    EndpointUpdateApplyFailureStoring,
    @unchecked Sendable
{
    private static let recordName = "endpoint-update-apply-failure-v1.json"
    private static let temporaryName = ".endpoint-update-apply-failure-v1.json.tmp"
    private static let lockName = ".endpoint-update-apply-failure-v1.lock"
    private static let processLock = NSLock()

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t

    package init() {
        directory = "/private/var/db/brewmdm"
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
    }

    package init(rootWriterForServiceAccount: ()) throws {
        guard geteuid() == 0,
              let user = getpwnam("brewmdm"),
              let group = getgrnam("brewmdm"),
              group.pointee.gr_gid == user.pointee.pw_gid
        else {
            throw EndpointUpdateStoreError.persistence
        }
        directory = "/private/var/db/brewmdm"
        expectedOwnerID = user.pointee.pw_uid
        expectedGroupID = user.pointee.pw_gid
    }

    package init(testDirectory: String, expectedOwnerID: uid_t, expectedGroupID: gid_t) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
    }

    package func read() throws -> EndpointUpdateApplyFailureDrop? {
        try withExclusiveLock { directoryDescriptor in
            try readUnlocked(directoryDescriptor: directoryDescriptor)
        }
    }

    package func write(_ drop: EndpointUpdateApplyFailureDrop) throws {
        let encoded = try encode(drop)
        try withExclusiveLock { directoryDescriptor in
            try removeSafeTemporaryRecord(directoryDescriptor: directoryDescriptor)
            let descriptor = openat(
                directoryDescriptor,
                Self.temporaryName,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else { throw EndpointUpdateStoreError.persistence }
            var published = false
            defer {
                _ = close(descriptor)
                if !published {
                    _ = unlinkat(directoryDescriptor, Self.temporaryName, 0)
                }
            }
            guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
                  try isSafeFile(descriptor, allowsEmpty: true)
            else {
                throw EndpointUpdateStoreError.persistence
            }
            try writeAll(encoded, descriptor: descriptor)
            guard fsync(descriptor) == 0,
                  renameat(
                    directoryDescriptor,
                    Self.temporaryName,
                    directoryDescriptor,
                    Self.recordName
                  ) == 0,
                  fsync(directoryDescriptor) == 0
            else {
                throw EndpointUpdateStoreError.persistence
            }
            published = true
        }
    }

    package func clear() throws {
        try withExclusiveLock { directoryDescriptor in
            guard unlinkat(directoryDescriptor, Self.recordName, 0) == 0 || errno == ENOENT,
                  fsync(directoryDescriptor) == 0
            else {
                throw EndpointUpdateStoreError.persistence
            }
        }
    }

    private func withExclusiveLock<Result>(
        _ body: (Int32) throws -> Result
    ) throws -> Result {
        try Self.processLock.withLock {
            let directoryDescriptor = open(
                directory,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
            )
            guard directoryDescriptor >= 0 else { throw EndpointUpdateStoreError.persistence }
            defer { _ = close(directoryDescriptor) }
            var directoryStatus = stat()
            guard fstat(directoryDescriptor, &directoryStatus) == 0,
                  (directoryStatus.st_mode & S_IFMT) == S_IFDIR,
                  directoryStatus.st_uid == expectedOwnerID,
                  directoryStatus.st_gid == expectedGroupID,
                  (directoryStatus.st_mode & (S_IWGRP | S_IWOTH)) == 0
            else {
                throw EndpointUpdateStoreError.persistence
            }
            var createdLock = false
            var lockDescriptor = openat(
                directoryDescriptor,
                Self.lockName,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            if lockDescriptor >= 0 {
                createdLock = true
            } else if errno == EEXIST {
                lockDescriptor = openat(
                    directoryDescriptor,
                    Self.lockName,
                    O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
                )
            }
            guard lockDescriptor >= 0 else { throw EndpointUpdateStoreError.persistence }
            defer { _ = close(lockDescriptor) }
            guard (!createdLock
                    || (fchown(lockDescriptor, expectedOwnerID, expectedGroupID) == 0
                        && fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0)),
                  try isSafeFile(lockDescriptor, allowsEmpty: true),
                  flock(lockDescriptor, LOCK_EX) == 0
            else {
                throw EndpointUpdateStoreError.persistence
            }
            defer { _ = flock(lockDescriptor, LOCK_UN) }
            return try body(directoryDescriptor)
        }
    }

    private func readUnlocked(directoryDescriptor: Int32) throws -> EndpointUpdateApplyFailureDrop? {
        let descriptor = openat(
            directoryDescriptor,
            Self.recordName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw EndpointUpdateStoreError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(descriptor, allowsEmpty: false) else {
            throw EndpointUpdateStoreError.persistence
        }
        return try decode(readAll(descriptor))
    }

    private func removeSafeTemporaryRecord(directoryDescriptor: Int32) throws {
        let descriptor = openat(
            directoryDescriptor,
            Self.temporaryName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw EndpointUpdateStoreError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(descriptor, allowsEmpty: true),
              unlinkat(directoryDescriptor, Self.temporaryName, 0) == 0,
              fsync(directoryDescriptor) == 0
        else {
            throw EndpointUpdateStoreError.persistence
        }
    }

    private func isSafeFile(_ descriptor: Int32, allowsEmpty: Bool) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw EndpointUpdateStoreError.persistence
        }
        return (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            && status.st_nlink == 1
            && status.st_size <= EndpointUpdateLimitsV1.outerIngressBytes
            && (allowsEmpty || status.st_size > 0)
    }

    private func readAll(_ descriptor: Int32) throws -> Data {
        var output = Data()
        var buffer = [UInt8](
            repeating: 0,
            count: EndpointUpdateLimitsV1.outerIngressBytes
        )
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw EndpointUpdateStoreError.persistence }
            if count == 0 { return output }
            guard output.count <= EndpointUpdateLimitsV1.outerIngressBytes - count else {
                throw EndpointUpdateStoreError.persistence
            }
            output.append(buffer, count: count)
        }
    }

    private func writeAll(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                throw EndpointUpdateStoreError.persistence
            }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw EndpointUpdateStoreError.persistence }
                offset += count
            }
        }
    }

    private func encode(_ drop: EndpointUpdateApplyFailureDrop) throws -> Data {
        // The drop is validated as a refusal request rather than a stage
        // request now that it carries a cause: same closed vocabulary, and the
        // root-written file cannot hold a value the wire would refuse.
        let data = try JSONSerialization.data(
            withJSONObject: [
                "manifestId": drop.manifestID,
                "stage": EndpointUpdateFailureStageV1.apply.rawValue,
                "cause": drop.cause.rawValue,
            ],
            options: [.sortedKeys]
        )
        guard data.count <= EndpointUpdateLimitsV1.outerIngressBytes,
              (try? EndpointUpdateProtocolV1.decodeRefusalRequest(data)) != nil
        else {
            throw EndpointUpdateStoreError.persistence
        }
        return data
    }

    private func decode(_ data: Data) throws -> EndpointUpdateApplyFailureDrop {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["manifestId", "stage", "cause"],
              let manifestID = object["manifestId"] as? String,
              object["stage"] as? String == EndpointUpdateFailureStageV1.apply.rawValue,
              let rawCause = object["cause"] as? String,
              let cause = EndpointUpdateFailureCauseV1(rawValue: rawCause)
        else {
            throw EndpointUpdateStoreError.persistence
        }
        let drop = EndpointUpdateApplyFailureDrop(manifestID: manifestID, cause: cause)
        guard try encode(drop) == data else { throw EndpointUpdateStoreError.persistence }
        return drop
    }
}

package struct EndpointUpdateTerminalOutcomeCandidate: Equatable, Sendable {
    package let manifestID: String
    package let outcome: EndpointUpdateTerminalOutcomeV1
    /// Nil exactly when the outcome is `applied`. An `applied` carrying a
    /// failure, or a `failed` carrying none, reads as attributed when it is not
    /// -- worse than the boolean this replaces -- and the server refuses both.
    package let failure: EndpointUpdateFailureV1?

    package init(
        manifestID: String,
        outcome: EndpointUpdateTerminalOutcomeV1,
        failure: EndpointUpdateFailureV1?
    ) {
        self.manifestID = manifestID
        self.outcome = outcome
        self.failure = failure
    }
}

package struct EndpointUpdateTerminalOutcomeComposition<
    Store: EndpointUpdateStagingStore,
    Verifier: EndpointUpdateSignatureVerifier,
    FailureStore: EndpointUpdateApplyFailureStoring
>: Sendable {
    private let stager: EndpointUpdateStager<Store, Verifier>
    private let failureStore: FailureStore
    private let installedReleaseVersion: @Sendable () throws -> String

    package init(
        stager: EndpointUpdateStager<Store, Verifier>,
        failureStore: FailureStore,
        installedReleaseVersion: @escaping @Sendable () throws -> String
    ) {
        self.stager = stager
        self.failureStore = failureStore
        self.installedReleaseVersion = installedReleaseVersion
    }

    package func compose() throws -> EndpointUpdateTerminalOutcomeCandidate? {
        guard let staged = try stager.stagedForTerminalOutcome() else { return nil }
        if try installedReleaseVersion() == staged.releaseVersion {
            return EndpointUpdateTerminalOutcomeCandidate(
                manifestID: staged.manifestID,
                outcome: .applied,
                failure: nil
            )
        }
        guard let drop = try failureStore.read(), drop.manifestID == staged.manifestID else {
            return nil
        }
        return EndpointUpdateTerminalOutcomeCandidate(
            manifestID: staged.manifestID,
            outcome: .failed,
            failure: EndpointUpdateFailureV1(stage: .apply, cause: drop.cause)
        )
    }

    @discardableResult
    package func reconcile<ReceiptStore: EndpointUpdateReceiptStoring>(
        with journal: EndpointUpdateReceiptJournal<ReceiptStore>
    ) async throws -> Bool {
        guard let candidate = try compose() else { return false }
        try await journal.enqueueStage(manifestID: candidate.manifestID)
        try await journal.drain()
        try await journal.enqueueTerminal(
            manifestID: candidate.manifestID,
            outcome: candidate.outcome,
            failure: candidate.failure
        )
        try await journal.drain()
        return true
    }
}
