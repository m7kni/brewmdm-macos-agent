import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization

package enum EndpointUpdateStoreError: Error, Equatable, Sendable {
    case persistence
}

/// Called under the writer lock. A process can die between exclusive
/// creation and rename. Only reclaim a private, single-link staging file.
private func removeInterruptedWrite(_ name: String, in directory: Int32, owner: uid_t, group: gid_t) throws {
    var status = stat()
    guard fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
        if errno == ENOENT { return }
        throw EndpointUpdateStoreError.persistence
    }
    guard (status.st_mode & S_IFMT) == S_IFREG,
          status.st_mode & 0o7777 == 0o600,
          status.st_uid == owner, status.st_gid == group,
          status.st_nlink == 1, unlinkat(directory, name, 0) == 0
    else { throw EndpointUpdateStoreError.persistence }
}

package protocol EndpointUpdateStagedPackageReading: Sendable {
    func read() throws -> EndpointUpdateStagedPackage?
}

package final class InMemoryEndpointUpdateStore: EndpointUpdateStagingStore, Sendable {
    private let staged = Mutex<EndpointUpdateStagedPackage?>(nil)

    package init() {}

    package func replace(_ staged: EndpointUpdateStagedPackage) throws {
        self.staged.withLock { $0 = staged }
    }

    package func read() throws -> EndpointUpdateStagedPackage? {
        staged.withLock { $0 }
    }

    package func clear() throws {
        staged.withLock { $0 = nil }
    }
}

package final class InMemoryEndpointUpdateRollbackFloorStore: EndpointUpdateRollbackFloorStore, Sendable {
    private let floor = Mutex<UInt64?>(nil)

    package init() {}

    package func advance(to candidate: UInt64) throws -> EndpointUpdateRollbackFloorAcceptance {
        floor.withLock { floor in
            guard let current = floor else {
                floor = candidate
                return .advanced
            }
            guard candidate >= current else { return .rejected }
            guard candidate != current else { return .unchanged }
            floor = candidate
            return .advanced
        }
    }

    package func current() throws -> UInt64? {
        floor.withLock { $0 }
    }
}

package final class DarwinEndpointUpdateStore: EndpointUpdateStagingStore, Sendable {
    private static let packageName = "endpoint-update-stage-v1.pkg"
    private static let packageTemporaryName = ".endpoint-update-stage-v1.pkg.tmp"
    private static let recordName = "endpoint-update-stage-v1.json"
    private static let recordTemporaryName = ".endpoint-update-stage-v1.json.tmp"
    private static let lockName = ".endpoint-update-stage-v1.lock"
    private static let processLock = Mutex(())

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let writeBytes: @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    /// True for the root reader: it never creates, re-owns or re-modes anything in
    /// the service home, so an absent lock means an empty slot.
    private let readsExistingLockOnly: Bool

    /// The lock does not exist and this store is not allowed to create it.
    private struct LockAbsent: Error {}

    package init() {
        directory = "/private/var/db/brewmdm"
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
        writeBytes = { Darwin.write($0, $1, $2) }
        readsExistingLockOnly = false
    }

    package init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        readsExistingLockOnly: Bool = false,
        writeBytes: @escaping @Sendable (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }
    ) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.writeBytes = writeBytes
        self.readsExistingLockOnly = readsExistingLockOnly
    }

    package func replace(_ staged: EndpointUpdateStagedPackage) throws {
        try withExclusiveDirectoryLock { directoryDescriptor in
            guard staged.packageData.count <= EndpointUpdateLimitsV1.maximumPackageSizeBytes else {
                throw EndpointUpdateStoreError.persistence
            }
            let manifestTransport = try JSONEncoder().encode(staged.manifest)
            guard manifestTransport.count <= EndpointUpdateLimitsV1.outerIngressBytes,
                  staged.packageData.count == staged.manifest.packageSizeBytes,
                  DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
                      Data(SHA256.hash(data: staged.packageData))
                  ) == staged.manifest.packageSha256
            else {
                throw EndpointUpdateStoreError.persistence
            }
            for name in [Self.packageTemporaryName, Self.recordTemporaryName] {
                try removeInterruptedWrite(name, in: directoryDescriptor, owner: expectedOwnerID, group: expectedGroupID)
            }
            // Reserve and sync both files before either published name changes.
            // The old manifest must still describe the old package on ENOSPC.
            try prepare(staged.packageData, in: directoryDescriptor, named: Self.packageTemporaryName)
            defer { _ = unlinkat(directoryDescriptor, Self.packageTemporaryName, 0) }
            try prepare(
                try JSONEncoder().encode(Record(manifestTransport: manifestTransport)),
                in: directoryDescriptor, named: Self.recordTemporaryName
            )
            guard renameat(directoryDescriptor, Self.packageTemporaryName, directoryDescriptor, Self.packageName) == 0 else {
                _ = unlinkat(directoryDescriptor, Self.recordTemporaryName, 0)
                throw EndpointUpdateStoreError.persistence
            }
            try publishManifest(in: directoryDescriptor)
        }
    }

    package func read() throws -> EndpointUpdateStagedPackage? {
        do {
            return try readLocked()
        } catch is LockAbsent {
            return nil
        }
    }

    private func publishManifest(in directory: Int32) throws {
        guard renameat(directory, Self.recordTemporaryName, directory, Self.recordName) == 0 else {
            throw EndpointUpdateStoreError.persistence
        }
        _ = fsync(directory)
    }

    private func readLocked() throws -> EndpointUpdateStagedPackage? {
        try withExclusiveDirectoryLock { directory in
            let published = try readFile(
                directoryDescriptor: directory, named: Self.recordName,
                maximumBytes: EndpointUpdateLimitsV1.outerIngressBytes
            )
            // The package rename consumes its temporary. Before that point even
            // a matching digest can belong to the previous release.
            var status = stat()
            var pending: Data?
            if !readsExistingLockOnly,
               fstatat(directory, Self.packageTemporaryName, &status, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                pending = try? readFile(
                    directoryDescriptor: directory, named: Self.recordTemporaryName,
                    maximumBytes: EndpointUpdateLimitsV1.outerIngressBytes
                )
            }
            guard published != nil || pending != nil else { return nil }
            guard let package = try readFile(
                directoryDescriptor: directory, named: Self.packageName,
                maximumBytes: EndpointUpdateLimitsV1.maximumPackageSizeBytes
            ) else { throw EndpointUpdateStoreError.persistence }
            let digest = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(SHA256.hash(data: package)))
            func matchingManifest(_ data: Data?) -> EndpointUpdateManifestV1? {
                guard let data, let record = try? JSONDecoder().decode(Record.self, from: data),
                      let manifest = try? EndpointUpdateProtocolV1.decodeManifest(record.manifestTransport),
                      package.count == manifest.packageSizeBytes, digest == manifest.packageSha256
                else { return nil }
                return manifest
            }
            if let manifest = matchingManifest(pending) {
                try publishManifest(in: directory)
                return EndpointUpdateStagedPackage(manifest: manifest, packageData: package)
            }
            guard let manifest = matchingManifest(published) else { throw EndpointUpdateStoreError.persistence }
            return EndpointUpdateStagedPackage(manifest: manifest, packageData: package)
        }
    }

    package func clear() throws {
        try withExclusiveDirectoryLock { directoryDescriptor in
            for name in [Self.recordTemporaryName, Self.recordName, Self.packageName] {
                guard unlinkat(directoryDescriptor, name, 0) == 0 || errno == ENOENT else {
                    throw EndpointUpdateStoreError.persistence
                }
            }
            guard fsync(directoryDescriptor) == 0 else {
                throw EndpointUpdateStoreError.persistence
            }
        }
    }

    private func withExclusiveDirectoryLock<Result: Sendable>(
        _ body: @Sendable (Int32) throws -> Result
    ) throws -> Result {
        try Self.processLock.withLock { _ in
            try withExclusiveDirectoryLockUnlocked(body)
        }
    }

    private func withExclusiveDirectoryLockUnlocked<Result: Sendable>(
        _ body: @Sendable (Int32) throws -> Result
    ) throws -> Result {
        let directoryDescriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directoryDescriptor >= 0 else { throw EndpointUpdateStoreError.persistence }
        defer { _ = close(directoryDescriptor) }
        var status = stat()
        guard fstat(directoryDescriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else {
            throw EndpointUpdateStoreError.persistence
        }
        var createdLock = false
        var lockDescriptor: Int32 = -1
        if !readsExistingLockOnly {
            lockDescriptor = openat(
                directoryDescriptor,
                Self.lockName,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            createdLock = lockDescriptor >= 0
        }
        if lockDescriptor < 0, readsExistingLockOnly || errno == EEXIST {
            lockDescriptor = openat(
                directoryDescriptor,
                Self.lockName,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            if lockDescriptor < 0, readsExistingLockOnly, errno == ENOENT {
                throw LockAbsent()
            }
        }
        guard lockDescriptor >= 0 else { throw EndpointUpdateStoreError.persistence }
        defer { _ = close(lockDescriptor) }
        // Only a lock created by this call is re-owned; a pre-existing inode is
        // checked and never changed.
        guard !createdLock
                || (fchown(lockDescriptor, expectedOwnerID, expectedGroupID) == 0
                    && fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0)
        else {
            throw EndpointUpdateStoreError.persistence
        }
        var lockStatus = stat()
        guard fstat(lockDescriptor, &lockStatus) == 0,
              (lockStatus.st_mode & S_IFMT) == S_IFREG,
              lockStatus.st_uid == expectedOwnerID,
              lockStatus.st_gid == expectedGroupID,
              (lockStatus.st_mode & 0o7777) == (S_IRUSR | S_IWUSR),
              lockStatus.st_nlink == 1,
              flock(lockDescriptor, LOCK_EX) == 0
        else {
            throw EndpointUpdateStoreError.persistence
        }
        defer { _ = flock(lockDescriptor, LOCK_UN) }
        return try body(directoryDescriptor)
    }

    private func readFile(directoryDescriptor: Int32, named name: String, maximumBytes: Int) throws -> Data? {
        let descriptor = openat(directoryDescriptor, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw EndpointUpdateStoreError.persistence
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_nlink == 1,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              status.st_size > 0,
              status.st_size <= maximumBytes
        else {
            throw EndpointUpdateStoreError.persistence
        }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: min(maximumBytes, EndpointUpdateLimitsV1.outerIngressBytes))
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw EndpointUpdateStoreError.persistence }
            if count == 0 { break }
            guard bytes.count <= maximumBytes - count else { throw EndpointUpdateStoreError.persistence }
            bytes.append(buffer, count: count)
        }
        return bytes
    }

    private func prepare(_ data: Data, in directoryDescriptor: Int32, named temporaryName: String) throws {
        let descriptor = openat(
            directoryDescriptor,
            temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw EndpointUpdateStoreError.persistence }
        var prepared = false
        defer {
            _ = close(descriptor)
            if !prepared { _ = unlinkat(directoryDescriptor, temporaryName, 0) }
        }
        guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
        else {
            throw EndpointUpdateStoreError.persistence
        }
        try writeAll(data, to: descriptor)
        guard fsync(descriptor) == 0 else { throw EndpointUpdateStoreError.persistence }
        prepared = true
    }

    private func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                throw EndpointUpdateStoreError.persistence
            }
            var written = 0
            while written < bytes.count {
                let count = writeBytes(
                    descriptor,
                    baseAddress.advanced(by: written),
                    bytes.count - written
                )
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else { throw EndpointUpdateStoreError.persistence }
                written += count
            }
        }
    }

    private struct Record: Codable {
        let manifestTransport: Data
    }
}

/// A root-only, read-only capability over the service-owned staging slot. It
/// resolves the service identity instead of binding ownership to geteuid().
package final class DarwinEndpointUpdateRootStagedPackageReader:
    EndpointUpdateStagedPackageReading,
    Sendable
{
    private let store: DarwinEndpointUpdateStore

    package init() throws {
        guard geteuid() == 0, let user = getpwnam("brewmdm")
        else {
            throw EndpointUpdateStoreError.persistence
        }
        let userID = user.pointee.pw_uid
        let primaryGroupID = user.pointee.pw_gid
        guard let group = getgrnam("brewmdm"),
              group.pointee.gr_gid == primaryGroupID
        else {
            throw EndpointUpdateStoreError.persistence
        }
        store = DarwinEndpointUpdateStore(
            testDirectory: "/private/var/db/brewmdm",
            expectedOwnerID: userID,
            expectedGroupID: primaryGroupID,
            readsExistingLockOnly: true
        )
    }

    package init(testDirectory: String, expectedOwnerID: uid_t, expectedGroupID: gid_t) {
        store = DarwinEndpointUpdateStore(
            testDirectory: testDirectory,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID,
            readsExistingLockOnly: true
        )
    }

    package func read() throws -> EndpointUpdateStagedPackage? {
        try store.read()
    }
}

package final class DarwinEndpointUpdateRollbackFloorStore: EndpointUpdateRollbackFloorStore, Sendable {
    private static let recordName = "endpoint-update-rollback-floor-v1"
    private static let temporaryName = ".endpoint-update-rollback-floor-v1.tmp"
    private static let lockName = ".endpoint-update-rollback-floor-v1.lock"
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

    package func advance(to candidate: UInt64) throws -> EndpointUpdateRollbackFloorAcceptance {
        try withExclusiveLock { directoryDescriptor in
            guard let existing = try currentUnlocked(directoryDescriptor: directoryDescriptor) else {
                try write(candidate, directoryDescriptor: directoryDescriptor)
                return .advanced
            }
            guard candidate >= existing else { return .rejected }
            guard candidate != existing else { return .unchanged }
            try write(candidate, directoryDescriptor: directoryDescriptor)
            return .advanced
        }
    }

    package func current() throws -> UInt64? {
        try withExclusiveLock { try currentUnlocked(directoryDescriptor: $0) }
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
        guard directoryDescriptor >= 0 else { throw EndpointUpdateStoreError.persistence }
        defer { _ = close(directoryDescriptor) }
        var status = stat()
        guard fstat(directoryDescriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else {
            throw EndpointUpdateStoreError.persistence
        }
        let lockDescriptor = openat(directoryDescriptor, Self.lockName, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH, S_IRUSR | S_IWUSR)
        guard lockDescriptor >= 0 else { throw EndpointUpdateStoreError.persistence }
        defer { _ = close(lockDescriptor) }
        guard fchown(lockDescriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0,
              flock(lockDescriptor, LOCK_EX) == 0
        else {
            throw EndpointUpdateStoreError.persistence
        }
        defer { _ = flock(lockDescriptor, LOCK_UN) }
        return try body(directoryDescriptor)
    }

    private func currentUnlocked(directoryDescriptor: Int32) throws -> UInt64? {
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
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_nlink == 1,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              status.st_size > 0,
              status.st_size <= EndpointUpdateLimitsV1.outerIngressBytes
        else {
            throw EndpointUpdateStoreError.persistence
        }
        var bytes = Data(count: Int(status.st_size))
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(
                    descriptor,
                    buffer.baseAddress?.advanced(by: offset),
                    buffer.count - offset
                )
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw EndpointUpdateStoreError.persistence }
            offset += count
        }
        var trailing: UInt8 = 0
        var trailingCount: Int
        repeat {
            trailingCount = Darwin.read(descriptor, &trailing, 1)
        } while trailingCount < 0 && errno == EINTR
        guard trailingCount == 0,
              let text = String(data: bytes, encoding: .utf8),
              let floor = UInt64(text),
              String(floor) == text
        else {
            throw EndpointUpdateStoreError.persistence
        }
        return floor
    }

    private func write(_ floor: UInt64, directoryDescriptor: Int32) throws {
        try removeInterruptedWrite(Self.temporaryName, in: directoryDescriptor, owner: expectedOwnerID, group: expectedGroupID)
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
            if !published { _ = unlinkat(directoryDescriptor, Self.temporaryName, 0) }
        }
        guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
        else {
            throw EndpointUpdateStoreError.persistence
        }
        let data = Data(String(floor).utf8)
        try writeAll(data, to: descriptor)
        guard fsync(descriptor) == 0,
              renameat(directoryDescriptor, Self.temporaryName, directoryDescriptor, Self.recordName) == 0,
              fsync(directoryDescriptor) == 0,
              try currentUnlocked(directoryDescriptor: directoryDescriptor) == floor
        else {
            throw EndpointUpdateStoreError.persistence
        }
        published = true
    }

    private func writeAll(_ data: Data, to descriptor: Int32) throws {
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
}
