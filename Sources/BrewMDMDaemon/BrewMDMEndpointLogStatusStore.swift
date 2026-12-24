import BrewMDMXPC
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

package enum BrewMDMEndpointLogStatusStoreError: Error, Equatable, Sendable {
    case persistenceFailure
    case incompatibleFormat
    case directory
    case lock
    case temporary
    case metadata
    case readback
    case rename
    case directorySync
}

package struct BrewMDMEndpointLogStatusStoreSystemCalls: Sendable {
    package let fsync: @Sendable (Int32) -> Int32

    package init(fsync: @escaping @Sendable (Int32) -> Int32) {
        self.fsync = fsync
    }

    package static let production = Self(fsync: { Darwin.fsync($0) })
}

package protocol BrewMDMEndpointLogStatusArtifactRemoving: Sendable {
    func removeEndpointLogStatusArtifacts() throws
}

package struct BrewMDMDiscardingEndpointLogStatusArtifactRemover:
    BrewMDMEndpointLogStatusArtifactRemoving,
    Sendable
{
    package init() {}
    package func removeEndpointLogStatusArtifacts() throws {}
}

package struct DarwinBrewMDMEndpointLogStatusArtifactRemover:
    BrewMDMEndpointLogStatusArtifactRemoving,
    Sendable
{
    private let directory: String
    private let resolveIdentity: @Sendable () -> (uid_t, gid_t)?

    package init() {
        directory = BrewMDMEndpointLogStatusStore.productionDirectory
        resolveIdentity = {
            guard let user = getpwnam("brewmdm"),
                  let group = getgrnam("brewmdm")
            else { return nil }
            return (user.pointee.pw_uid, group.pointee.gr_gid)
        }
    }

    package init(
        directory: String,
        resolveIdentity: @escaping @Sendable () -> (uid_t, gid_t)?
    ) {
        self.directory = directory
        self.resolveIdentity = resolveIdentity
    }

    package func removeEndpointLogStatusArtifacts() throws {
        var directoryMetadata = stat()
        guard lstat(directory, &directoryMetadata) == 0 else {
            if errno == ENOENT { return }
            throw BrewMDMEndpointLogStatusStoreError.directory
        }
        guard let (ownerID, groupID) = resolveIdentity() else {
            throw BrewMDMEndpointLogStatusStoreError.metadata
        }
        try BrewMDMEndpointLogStatusStore(
            directory: directory,
            expectedOwnerID: ownerID,
            expectedGroupID: groupID
        ).removeArtifacts()
    }
}

/// Presentation-only endpoint-log status. This store is never consulted for
/// authorization, recording, acknowledgement, signing, or upload decisions.
package final class BrewMDMEndpointLogStatusStore: @unchecked Sendable {
    package static let productionDirectory = "/private/var/db/brewmdm"
    package static let recordName = "endpoint-log-status.v1"
    package static let lockName = ".endpoint-log-status.v1.lock"
    package static let temporaryName = ".endpoint-log-status.v1.tmp"

    private static let magic = Data("BMDMELS1".utf8)
    private static let maximumBytes = 4096
    private static let processLock = NSLock()

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let systemCalls: BrewMDMEndpointLogStatusStoreSystemCalls
    private let lock = NSLock()
    private var incompatibleFormat = false
    private var commitIndeterminate = false

    package init() {
        directory = Self.productionDirectory
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
        systemCalls = .production
    }

    package init(
        testDirectory: URL,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        systemCalls: BrewMDMEndpointLogStatusStoreSystemCalls = .production
    ) {
        self.directory = testDirectory.path
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.systemCalls = systemCalls
    }

    fileprivate init(
        directory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        systemCalls: BrewMDMEndpointLogStatusStoreSystemCalls = .production
    ) {
        self.directory = directory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.systemCalls = systemCalls
    }

    /// Returns nil for absence, unsafe data, corruption, I/O failure, lock
    /// contention, or an unsupported future frame. Callers present unavailable.
    package func read() throws -> BrewMDMDaemonEndpointLogStreamStatus? {
        if lock.withLock({ incompatibleFormat }) { return nil }
        do {
            return try withExclusiveLock { _, _ in
                let record = try readRecord()
                if record != nil {
                    lock.withLock { commitIndeterminate = false }
                }
                return record
            }
        } catch BrewMDMEndpointLogStatusStoreError.incompatibleFormat {
            lock.withLock { incompatibleFormat = true }
            return nil
        } catch {
            return nil
        }
    }

    /// The rename is the commit point. Any error at or after it leaves the
    /// caller unable to claim the proposed presentation state.
    package func persist(_ status: BrewMDMDaemonEndpointLogStreamStatus) throws {
        guard status.state != .statusUnavailable,
              !lock.withLock({ incompatibleFormat })
        else { throw BrewMDMEndpointLogStatusStoreError.persistenceFailure }
        let bytes = try Self.encode(status)
        try withExclusiveLock { _, _ in
            if lock.withLock({ commitIndeterminate }) {
                do {
                    guard try readRecord() != nil else {
                        throw BrewMDMEndpointLogStatusStoreError.readback
                    }
                } catch BrewMDMEndpointLogStatusStoreError.incompatibleFormat {
                    lock.withLock { incompatibleFormat = true }
                    throw BrewMDMEndpointLogStatusStoreError.readback
                } catch {
                    throw BrewMDMEndpointLogStatusStoreError.readback
                }
                lock.withLock { commitIndeterminate = false }
            }
            try withDirectory { descriptor in
                try removeTemporaryIfSafe(directoryDescriptor: descriptor)
                let temporary = openat(
                    descriptor, Self.temporaryName,
                    O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                    S_IRUSR | S_IWUSR
                )
                guard temporary >= 0 else { throw BrewMDMEndpointLogStatusStoreError.temporary }
                var committed = false
                defer {
                    _ = close(temporary)
                    if !committed { _ = unlinkat(descriptor, Self.temporaryName, 0) }
                }
                guard fchown(temporary, expectedOwnerID, expectedGroupID) == 0,
                      fchmod(temporary, S_IRUSR | S_IWUSR) == 0
                else { throw BrewMDMEndpointLogStatusStoreError.metadata }
                try Self.write(bytes, to: temporary)
                guard systemCalls.fsync(temporary) == 0,
                      lseek(temporary, 0, SEEK_SET) == 0,
                      try readRecord(from: temporary) == status
                else { throw BrewMDMEndpointLogStatusStoreError.readback }
                guard renameat(descriptor, Self.temporaryName, descriptor, Self.recordName) == 0 else {
                    throw BrewMDMEndpointLogStatusStoreError.rename
                }
                committed = true
                guard systemCalls.fsync(descriptor) == 0 else {
                    lock.withLock { commitIndeterminate = true }
                    throw BrewMDMEndpointLogStatusStoreError.directorySync
                }
            }
        }
    }

    /// Removes the complete fixed-name presentation surface while holding its
    /// ordinary lock, then fsyncs and proves every name absent before return.
    package func removeArtifacts() throws {
        try withExclusiveLock { directoryDescriptor, _ in
            try removeArtifactIfSafe(
                Self.recordName,
                directoryDescriptor: directoryDescriptor,
                requireContents: true
            )
            try removeArtifactIfSafe(
                Self.temporaryName,
                directoryDescriptor: directoryDescriptor,
                requireContents: false
            )
            guard unlinkat(directoryDescriptor, Self.lockName, 0) == 0 else {
                throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
            }
            for name in [Self.recordName, Self.temporaryName, Self.lockName] {
                let probe = openat(
                    directoryDescriptor, name,
                    O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
                )
                if probe >= 0 { _ = close(probe) }
                guard probe < 0, errno == ENOENT else {
                    throw BrewMDMEndpointLogStatusStoreError.readback
                }
            }
            guard systemCalls.fsync(directoryDescriptor) == 0 else {
                throw BrewMDMEndpointLogStatusStoreError.directorySync
            }
        }
    }

    func withExclusiveLock<Result>(
        _ body: (Int32, Int32) throws -> Result
    ) throws -> Result {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        return try withDirectory { directoryDescriptor in
            let descriptor = openat(
                directoryDescriptor, Self.lockName,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            let lockDescriptor: Int32
            if descriptor >= 0 {
                guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                      fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
                else { _ = close(descriptor); throw BrewMDMEndpointLogStatusStoreError.metadata }
                lockDescriptor = descriptor
            } else if errno == EEXIST {
                lockDescriptor = openat(
                    directoryDescriptor, Self.lockName,
                    O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
                )
            } else {
                throw BrewMDMEndpointLogStatusStoreError.lock
            }
            guard lockDescriptor >= 0 else { throw BrewMDMEndpointLogStatusStoreError.lock }
            defer { _ = close(lockDescriptor) }
            var lockStatus = stat()
            guard fstat(lockDescriptor, &lockStatus) == 0,
                  (lockStatus.st_mode & S_IFMT) == S_IFREG,
                  lockStatus.st_nlink == 1,
                  lockStatus.st_uid == expectedOwnerID,
                  lockStatus.st_gid == expectedGroupID,
                  (lockStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            else { throw BrewMDMEndpointLogStatusStoreError.metadata }
            guard flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw BrewMDMEndpointLogStatusStoreError.lock
            }
            // A child may still share this open file description until exec.
            // Closing our copy alone would leave the next reader locked out.
            defer { _ = flock(lockDescriptor, LOCK_UN) }
            return try body(directoryDescriptor, lockDescriptor)
        }
    }

    private func removeArtifactIfSafe(
        _ name: String,
        directoryDescriptor: Int32,
        requireContents: Bool
    ) throws {
        let descriptor = openat(
            directoryDescriptor, name,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
        defer { _ = close(descriptor) }
        try validateRegularFile(descriptor, requireContents: requireContents)
        guard unlinkat(directoryDescriptor, name, 0) == 0 else {
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
    }

    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw BrewMDMEndpointLogStatusStoreError.directory }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else { throw BrewMDMEndpointLogStatusStoreError.directory }
        return try body(descriptor)
    }

    private func readRecord() throws -> BrewMDMDaemonEndpointLogStreamStatus? {
        try withDirectory { descriptor in
            let record = openat(
                descriptor, Self.recordName,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard record >= 0 else {
                if errno == ENOENT { return nil }
                throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
            }
            defer { _ = close(record) }
            return try readRecord(from: record)
        }
    }

    private func readRecord(from descriptor: Int32) throws -> BrewMDMDaemonEndpointLogStreamStatus {
        try validateRegularFile(descriptor)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: Self.maximumBytes)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw BrewMDMEndpointLogStatusStoreError.persistenceFailure }
            if count == 0 { break }
            guard data.count <= Self.maximumBytes - count else {
                throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
            }
            data.append(buffer, count: count)
        }
        return try Self.decode(data)
    }

    private func validateRegularFile(_ descriptor: Int32, requireContents: Bool = true) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_nlink == 1,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              (!requireContents || status.st_size > 0),
              status.st_size <= Self.maximumBytes
        else { throw BrewMDMEndpointLogStatusStoreError.persistenceFailure }
    }

    private func removeTemporaryIfSafe(directoryDescriptor: Int32) throws {
        let descriptor = openat(
            directoryDescriptor, Self.temporaryName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
        defer { _ = close(descriptor) }
        // A crash can leave the securely-created temporary file empty before
        // its first write. Metadata, not non-emptiness, decides whether this
        // fixed-name remnant is safe for this store to unlink.
        try validateRegularFile(descriptor, requireContents: false)
        guard unlinkat(directoryDescriptor, Self.temporaryName, 0) == 0 else {
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
    }

    private static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    bytes.baseAddress!.advanced(by: offset),
                    bytes.count - offset
                )
                guard count > 0 else { throw BrewMDMEndpointLogStatusStoreError.persistenceFailure }
                offset += count
            }
        }
    }

    private static func encode(_ status: BrewMDMDaemonEndpointLogStreamStatus) throws -> Data {
        let expiry = status.expiresAt.map { "\"\($0)\"" } ?? "null"
        let json =
            "{\"deliveryHealth\":\"\(status.deliveryHealth.rawValue)\"," +
            "\"expiresAt\":\(expiry)," +
            "\"lastAcknowledgedSequence\":\"\(status.lastAcknowledgedSequence)\"," +
            "\"state\":\"\(status.state.rawValue)\"}"
        let payload = Data(json.utf8)
        guard payload.count <= maximumBytes - magic.count - 4 - SHA256.Digest.byteCount else {
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
        var frame = magic
        let length = UInt32(payload.count)
        frame.append(UInt8((length >> 24) & 0xff))
        frame.append(UInt8((length >> 16) & 0xff))
        frame.append(UInt8((length >> 8) & 0xff))
        frame.append(UInt8(length & 0xff))
        frame.append(payload)
        frame.append(contentsOf: SHA256.hash(data: frame))
        return frame
    }

    private static func decode(_ frame: Data) throws -> BrewMDMDaemonEndpointLogStreamStatus {
        let header = magic.count + 4
        guard frame.count >= header + SHA256.Digest.byteCount,
              frame.prefix(magic.count) == magic
        else {
            if frame.prefix(7) == Data("BMDMELS".utf8) {
                throw BrewMDMEndpointLogStatusStoreError.incompatibleFormat
            }
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
        let digestOffset = frame.count - SHA256.Digest.byteCount
        let body = frame.prefix(digestOffset)
        guard Data(SHA256.hash(data: body)) == frame.suffix(SHA256.Digest.byteCount) else {
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
        let length = UInt32(frame[magic.count]) << 24 | UInt32(frame[magic.count + 1]) << 16
            | UInt32(frame[magic.count + 2]) << 8 | UInt32(frame[magic.count + 3])
        guard Int(length) == digestOffset - header,
              let object = try? JSONSerialization.jsonObject(with: Data(frame[header..<digestOffset])),
              let fields = object as? [String: Any],
              Set(fields.keys) == Set(["deliveryHealth", "expiresAt", "lastAcknowledgedSequence", "state"]),
              let rawState = fields["state"] as? String,
              let state = BrewMDMDaemonEndpointLogStreamState(rawValue: rawState),
              state != .statusUnavailable,
              let rawHealth = fields["deliveryHealth"] as? String,
              let health = EndpointLogDeliveryHealthStateV1(rawValue: rawHealth),
              let rawAcknowledged = fields["lastAcknowledgedSequence"] as? String,
              let acknowledged = UInt64(rawAcknowledged),
              String(acknowledged) == rawAcknowledged
        else { throw BrewMDMEndpointLogStatusStoreError.persistenceFailure }
        let expiry: UInt64?
        if fields["expiresAt"] is NSNull {
            expiry = nil
        } else if let rawExpiry = fields["expiresAt"] as? String,
                  let value = UInt64(rawExpiry),
                  String(value) == rawExpiry {
            expiry = value
        } else {
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
        let status = try BrewMDMDaemonEndpointLogStreamStatus(
            state: state,
            expiresAt: expiry,
            deliveryHealth: health,
            lastAcknowledgedSequence: acknowledged
        )
        guard try encode(status) == frame else {
            throw BrewMDMEndpointLogStatusStoreError.persistenceFailure
        }
        return status
    }
}
