import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization

package enum EndpointUpdateApplyAttemptStoreError: Error, Equatable, Sendable {
    case persistence
}

package enum EndpointUpdateApplyAttemptAcceptance: Equatable, Sendable {
    case allowed(attempt: Int)
    case exhausted
}

package protocol EndpointUpdateApplyAttemptStoring: Sendable {
    func consumeAttempt(
        manifestID: String,
        maximumAttempts: Int
    ) throws -> EndpointUpdateApplyAttemptAcceptance

    /// True when an attempt for this manifest was consumed and no installer
    /// run has since exited cleanly.
    func hasFailedAttempt(manifestID: String) throws -> Bool

    /// Retires the manifest's attempt counter once its installer run exited cleanly.
    func recordSuccess(manifestID: String) throws
}

package final class DarwinEndpointUpdateApplyAttemptStore:
    EndpointUpdateApplyAttemptStoring,
    Sendable
{
    private static let recordName = "endpoint-update-apply-attempts-v1.json"
    private static let temporaryName = ".endpoint-update-apply-attempts-v1.json.tmp"
    private static let lockName = ".endpoint-update-apply-attempts-v1.lock"
    private static let processLock = Mutex(())

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t

    package init() {
        directory = "/private/var/db/brewmdm-installer"
        expectedOwnerID = 0
        expectedGroupID = 0
    }

    package init(testDirectory: String, expectedOwnerID: uid_t, expectedGroupID: gid_t) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
    }

    package func consumeAttempt(
        manifestID: String,
        maximumAttempts: Int
    ) throws -> EndpointUpdateApplyAttemptAcceptance {
        guard maximumAttempts > 0 else { throw EndpointUpdateApplyAttemptStoreError.persistence }
        try validate(manifestID: manifestID)
        return try withExclusiveLock { directoryDescriptor in
            var record = try read(directoryDescriptor: directoryDescriptor) ?? Record()
            record.attemptsByManifest = record.attemptsByManifest.filter { $0.key == manifestID }
            let current = record.attemptsByManifest[manifestID] ?? 0
            guard current < maximumAttempts else { return .exhausted }
            let next = current + 1
            record.attemptsByManifest[manifestID] = next
            try write(record, directoryDescriptor: directoryDescriptor)
            return .allowed(attempt: next)
        }
    }

    package func hasFailedAttempt(manifestID: String) throws -> Bool {
        try validate(manifestID: manifestID)
        return try withExclusiveLock { directoryDescriptor in
            try read(directoryDescriptor: directoryDescriptor)?.attemptsByManifest[manifestID] != nil
        }
    }

    package func recordSuccess(manifestID: String) throws {
        try validate(manifestID: manifestID)
        try withExclusiveLock { directoryDescriptor in
            guard var record = try read(directoryDescriptor: directoryDescriptor),
                  record.attemptsByManifest.removeValue(forKey: manifestID) != nil
            else { return }
            if record.attemptsByManifest.isEmpty {
                guard unlinkat(directoryDescriptor, Self.recordName, 0) == 0,
                      fsync(directoryDescriptor) == 0
                else {
                    throw EndpointUpdateApplyAttemptStoreError.persistence
                }
            } else {
                try write(record, directoryDescriptor: directoryDescriptor)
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
            guard directoryDescriptor >= 0 else { throw EndpointUpdateApplyAttemptStoreError.persistence }
            defer { _ = close(directoryDescriptor) }
            var directoryStatus = stat()
            guard fstat(directoryDescriptor, &directoryStatus) == 0,
                  (directoryStatus.st_mode & S_IFMT) == S_IFDIR,
                  directoryStatus.st_uid == expectedOwnerID,
                  directoryStatus.st_gid == expectedGroupID,
                  (directoryStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
            else {
                throw EndpointUpdateApplyAttemptStoreError.persistence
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
            guard lockDescriptor >= 0 else { throw EndpointUpdateApplyAttemptStoreError.persistence }
            defer { _ = close(lockDescriptor) }
            guard (!createdLock
                    || (fchown(lockDescriptor, expectedOwnerID, expectedGroupID) == 0
                        && fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0)),
                  try isSafeFile(lockDescriptor, allowsEmpty: true, requiresEmpty: true),
                  flock(lockDescriptor, LOCK_EX) == 0
            else {
                throw EndpointUpdateApplyAttemptStoreError.persistence
            }
            defer { _ = flock(lockDescriptor, LOCK_UN) }
            return try body(directoryDescriptor)
        }
    }

    private func read(directoryDescriptor: Int32) throws -> Record? {
        let descriptor = openat(
            directoryDescriptor,
            Self.recordName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(descriptor, allowsEmpty: false) else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: EndpointUpdateLimitsV1.outerIngressBytes)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw EndpointUpdateApplyAttemptStoreError.persistence }
            if count == 0 { break }
            guard data.count <= EndpointUpdateLimitsV1.outerIngressBytes - count else {
                throw EndpointUpdateApplyAttemptStoreError.persistence
            }
            data.append(buffer, count: count)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["attemptsByManifest"],
              let values = object["attemptsByManifest"] as? [String: Any],
              !values.isEmpty
        else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        var attemptsByManifest: [String: Int] = [:]
        for (manifestID, value) in values {
            guard let attempts = value as? Int, attempts > 0 else {
                throw EndpointUpdateApplyAttemptStoreError.persistence
            }
            try validate(manifestID: manifestID)
            attemptsByManifest[manifestID] = attempts
        }
        let record = Record(attemptsByManifest: attemptsByManifest)
        guard try encode(record) == data else { throw EndpointUpdateApplyAttemptStoreError.persistence }
        return record
    }

    private func write(_ record: Record, directoryDescriptor: Int32) throws {
        let data = try encode(record)
        try removeSafeTemporaryRecord(directoryDescriptor: directoryDescriptor)
        let descriptor = openat(
            directoryDescriptor,
            Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw EndpointUpdateApplyAttemptStoreError.persistence }
        var published = false
        defer {
            _ = close(descriptor)
            if !published { _ = unlinkat(directoryDescriptor, Self.temporaryName, 0) }
        }
        guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
              try isSafeFile(descriptor, allowsEmpty: true)
        else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                throw EndpointUpdateApplyAttemptStoreError.persistence
            }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw EndpointUpdateApplyAttemptStoreError.persistence }
                offset += count
            }
        }
        guard fsync(descriptor) == 0,
              renameat(
                directoryDescriptor,
                Self.temporaryName,
                directoryDescriptor,
                Self.recordName
              ) == 0,
              fsync(directoryDescriptor) == 0
        else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        published = true
    }

    private func removeSafeTemporaryRecord(directoryDescriptor: Int32) throws {
        let descriptor = openat(
            directoryDescriptor,
            Self.temporaryName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(descriptor, allowsEmpty: true),
              unlinkat(directoryDescriptor, Self.temporaryName, 0) == 0,
              fsync(directoryDescriptor) == 0
        else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
    }

    private func isSafeFile(
        _ descriptor: Int32,
        allowsEmpty: Bool,
        requiresEmpty: Bool = false
    ) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        return (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            && status.st_nlink == 1
            && status.st_size <= EndpointUpdateLimitsV1.outerIngressBytes
            && (allowsEmpty || status.st_size > 0)
            && (!requiresEmpty || status.st_size == 0)
    }

    private func encode(_ record: Record) throws -> Data {
        guard !record.attemptsByManifest.isEmpty else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        for (manifestID, attempts) in record.attemptsByManifest {
            try validate(manifestID: manifestID)
            guard attempts > 0 else { throw EndpointUpdateApplyAttemptStoreError.persistence }
        }
        let data = try JSONSerialization.data(
            withJSONObject: ["attemptsByManifest": record.attemptsByManifest],
            options: [.sortedKeys]
        )
        guard data.count <= EndpointUpdateLimitsV1.outerIngressBytes else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        return data
    }

    private func validate(manifestID: String) throws {
        guard EndpointUpdateManifestID.isCanonical(manifestID) else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
    }

    private struct Record {
        var attemptsByManifest: [String: Int] = [:]
    }
}
