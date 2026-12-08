import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization

package struct EndpointUpdateApplyFailureDrop: Equatable, Sendable {
    package let manifestID: String
    package let stage: EndpointUpdateFailureStageV1
    /// The closed-vocabulary reason for this terminal refusal. The root job is
    /// the only writer and records it at the throwing site rather than
    /// inferring it during daemon reconciliation.
    package let cause: EndpointUpdateFailureCauseV1
    /// True for a hold, not a terminal refusal: an installer run exited
    /// non-zero after it may already have replaced the bundle, and the root job
    /// still owns the retry. The daemon reads the replaced bundle version as
    /// "applied" after any restart, so it must not report an outcome or clear
    /// the staged package while this is set for the staged manifest.
    package let retryPending: Bool

    package init(
        manifestID: String,
        stage: EndpointUpdateFailureStageV1,
        cause: EndpointUpdateFailureCauseV1,
        retryPending: Bool = false
    ) {
        self.manifestID = manifestID
        self.stage = stage
        self.cause = cause
        self.retryPending = retryPending
    }
}

package protocol EndpointUpdateApplyFailureStoring: Sendable {
    func read() throws -> EndpointUpdateApplyFailureDrop?
    func write(_ drop: EndpointUpdateApplyFailureDrop) throws
    func clear() throws
}

package final class InMemoryEndpointUpdateApplyFailureStore:
    EndpointUpdateApplyFailureStoring,
    Sendable
{
    private let drop: Mutex<EndpointUpdateApplyFailureDrop?>

    package init(_ drop: EndpointUpdateApplyFailureDrop? = nil) {
        self.drop = Mutex(drop)
    }

    package func read() throws -> EndpointUpdateApplyFailureDrop? {
        drop.withLock { $0 }
    }

    package func write(_ drop: EndpointUpdateApplyFailureDrop) throws {
        self.drop.withLock { $0 = drop }
    }

    package func clear() throws {
        drop.withLock { $0 = nil }
    }
}

package final class DarwinEndpointUpdateApplyFailureStore:
    EndpointUpdateApplyFailureStoring,
    Sendable
{
    private static let recordName = "endpoint-update-apply-failure-v1.json"
    private static let temporaryName = ".endpoint-update-apply-failure-v1.json.tmp"
    private static let lockName = ".endpoint-update-apply-failure-v1.lock"
    private static let processLock = Mutex(())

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

    private func withExclusiveLock<Result: Sendable>(
        _ body: @Sendable (Int32) throws -> Result
    ) throws -> Result {
        try Self.processLock.withLock { _ in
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
        let refusal: [String: Any] = [
            "manifestId": drop.manifestID,
            "stage": drop.stage.rawValue,
            "cause": drop.cause.rawValue,
        ]
        let refusalData = try JSONSerialization.data(
            withJSONObject: refusal,
            options: [.sortedKeys]
        )
        guard refusalData.count <= EndpointUpdateLimitsV1.outerIngressBytes,
              (try? EndpointUpdateProtocolV1.decodeRefusalRequest(refusalData)) != nil
        else {
            throw EndpointUpdateStoreError.persistence
        }
        guard drop.retryPending else { return refusalData }
        var held = refusal
        held["retryPending"] = true
        let data = try JSONSerialization.data(withJSONObject: held, options: [.sortedKeys])
        guard data.count <= EndpointUpdateLimitsV1.outerIngressBytes else {
            throw EndpointUpdateStoreError.persistence
        }
        return data
    }

    private func decode(_ data: Data) throws -> EndpointUpdateApplyFailureDrop {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["manifestId", "stage", "cause"]
                || Set(object.keys) == ["manifestId", "stage", "cause", "retryPending"],
              let manifestID = object["manifestId"] as? String,
              let rawStage = object["stage"] as? String,
              let stage = EndpointUpdateFailureStageV1(rawValue: rawStage),
              let rawCause = object["cause"] as? String,
              let cause = EndpointUpdateFailureCauseV1(rawValue: rawCause)
        else {
            throw EndpointUpdateStoreError.persistence
        }
        let drop = EndpointUpdateApplyFailureDrop(
            manifestID: manifestID,
            stage: stage,
            cause: cause,
            retryPending: object["retryPending"] != nil
        )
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
        let stored = try failureStore.read()
        // A hold is not a terminal refusal: it never composes a failed outcome.
        let drop = stored?.retryPending == false ? stored : nil
        let staged: EndpointUpdateTerminalStagedManifest?
        do {
            staged = try stager.stagedForTerminalOutcome()
        } catch {
            // The root job has already read this staged record and durably
            // attributed its refusal. A second daemon-side validation must not
            // erase that terminal answer merely because the same bytes now fail
            // validation here.
            guard let drop else { throw error }
            return failedCandidate(for: drop)
        }
        guard let staged else { return nil }
        // The root job's failed installer run may have replaced the bundle, so
        // version equality proves nothing until that retry finishes: report
        // nothing and leave the staged package for it.
        if let stored, stored.retryPending, stored.manifestID == staged.manifestID {
            return nil
        }
        // An exhausted retry budget leaves the replaced bundle on disk, so the
        // installed version still equals the staged one: the root job's own
        // terminal installer verdict for this manifest outranks that equality.
        // Only these causes are final; no later run can complete the install
        // once the attempt budget is spent or the manifest has expired between
        // attempts (the expiry drop replaces the retry hold, so the replaced
        // bundle's version equality must not read as success).
        if let drop, drop.manifestID == staged.manifestID,
           drop.cause == .installerFailed || drop.cause == .applyAttemptsExhausted
            || drop.cause == .manifestExpired {
            return failedCandidate(for: drop)
        }
        if try installedReleaseVersion() == staged.releaseVersion {
            return EndpointUpdateTerminalOutcomeCandidate(
                manifestID: staged.manifestID,
                outcome: .applied,
                failure: nil
            )
        }
        guard let drop, drop.manifestID == staged.manifestID else {
            return nil
        }
        return failedCandidate(for: drop)
    }

    private func failedCandidate(
        for drop: EndpointUpdateApplyFailureDrop
    ) -> EndpointUpdateTerminalOutcomeCandidate {
        return EndpointUpdateTerminalOutcomeCandidate(
            manifestID: drop.manifestID,
            outcome: .failed,
            failure: EndpointUpdateFailureV1(stage: drop.stage, cause: drop.cause)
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
