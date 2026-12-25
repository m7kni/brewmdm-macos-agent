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
    private let syscalls: EndpointUpdatePOSIXSyscalls

    package init() {
        directory = "/private/var/db/brewmdm-installer"
        expectedOwnerID = 0
        expectedGroupID = 0
        syscalls = .live
    }

    package init(testDirectory: String, expectedOwnerID: uid_t, expectedGroupID: gid_t) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        syscalls = .live
    }

    init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        syscalls: EndpointUpdatePOSIXSyscalls
    ) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.syscalls = syscalls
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
            do {
                return try EndpointUpdatePOSIXIO.withExclusiveDirectoryLock(
                    configuration: EndpointUpdateDirectoryLockConfiguration(
                        directory: directory,
                        lockName: Self.lockName,
                        expectedOwnerID: expectedOwnerID,
                        expectedGroupID: expectedGroupID,
                        directoryMode: .ownerOnly,
                        lockFile: .createOrValidateExisting(filePolicy(size: .empty))
                    ),
                    syscalls: syscalls,
                    body
                )
            } catch is EndpointUpdatePOSIXIOError {
                throw EndpointUpdateApplyAttemptStoreError.persistence
            }
        }
    }

    private func read(directoryDescriptor: Int32) throws -> Record? {
        guard let data = try EndpointUpdatePOSIXIO.readOptionalFile(
            named: Self.recordName,
            in: directoryDescriptor,
            policy: filePolicy(size: .nonEmptyAtMost(EndpointUpdateLimitsV1.outerIngressBytes)),
            maximumBytes: EndpointUpdateLimitsV1.outerIngressBytes,
            syscalls: syscalls
        ) else {
            return nil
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
        let temporaryPolicy = filePolicy(size: .atMost(EndpointUpdateLimitsV1.outerIngressBytes))
        try EndpointUpdatePOSIXIO.removeSafeTemporaryByOpening(
            Self.temporaryName,
            in: directoryDescriptor,
            policy: temporaryPolicy
        )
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
              try EndpointUpdatePOSIXIO.isSafeFile(descriptor, policy: temporaryPolicy)
        else {
            throw EndpointUpdateApplyAttemptStoreError.persistence
        }
        try EndpointUpdatePOSIXIO.writeAll(data, to: descriptor, syscalls: syscalls)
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

    private func filePolicy(size: EndpointUpdateFileSizePolicy) -> EndpointUpdateFileSafetyPolicy {
        EndpointUpdateFileSafetyPolicy(
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID,
            size: size
        )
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
