import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization

struct DarwinAtomicPolicyTrustStoreSystemCalls: Sendable {
    let read: @Sendable (Int32, UnsafeMutableRawPointer?, Int) -> Int
    let fsync: @Sendable (Int32) -> Int32
    let rename: @Sendable (Int32, Int32) -> Int32

    static let live = Self(
        read: { Darwin.read($0, $1, $2) },
        fsync: { Darwin.fsync($0) },
        rename: {
            Darwin.renameat(
                $0,
                ".policy-trust-state.v2.tmp",
                $1,
                "policy-trust-state.v2"
            )
        }
    )
}

package final class DarwinAtomicPolicyTrustStore: PolicyTrustStore, Sendable {
    private static let productionDirectory = "/private/var/db/brewmdm"
    private static let recordName = "policy-trust-state.v2"
    private static let temporaryName = ".policy-trust-state.v2.tmp"
    private static let lockName = ".policy-trust-state.v2.lock"
    private static let magic = Data("BMDMPTS2".utf8)
    private static let digestBytes = EffectivePolicyV2Generated.payloadDigestBytes
    private static let maximumFileBytes = magic.count + MemoryLayout<UInt32>.size
        + VerifiedPolicyStateCodec.maximumRecordBytes + digestBytes
    private static let processLock = Mutex(())

    private let directory: String
    private let onLock: (@Sendable (Int32) -> Void)?
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let systemCalls: DarwinAtomicPolicyTrustStoreSystemCalls

    package init() {
        onLock = nil
        directory = Self.productionDirectory
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
        systemCalls = .live
    }

    package init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        onLock: (@Sendable (Int32) -> Void)? = nil
    ) {
        self.onLock = onLock
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        systemCalls = .live
    }

    init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        systemCalls: DarwinAtomicPolicyTrustStoreSystemCalls
    ) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        onLock = nil
        self.systemCalls = systemCalls
    }

    package func transaction<Result: Sendable>(
        _ body: @Sendable (PolicyTrustStoreRecord) throws -> PolicyTrustStoreMutation<Result>
    ) async throws -> Result {
        try withExclusiveLock {
            let current = try readRecord()
            switch try body(current) {
            case .noChange(let result):
                return result
            case .replace(let successor, let result):
                try persist(successor)
                return result
            }
        }
    }

    /// A verified snapshot for a last-moment launch check that cannot suspend.
    package func currentRecord() throws -> PolicyTrustStoreRecord {
        try withExclusiveLock { try readRecord() }
    }

    /// Keep publication out between the final policy decision and posix_spawn.
    /// The synchronous body must not re-enter the store or wait for the child.
    func withCurrentRecord<Result: Sendable>(
        _ body: (PolicyTrustStoreRecord) throws -> Result
    ) throws -> Result {
        try withExclusiveLock { try body(readRecord()) }
    }

    /// Display only: reads a complete, atomically published record without creating a lock file or
    /// waiting for a writer. This does not re-authorise the policy or report convergence.
    package func appliedPolicyRevisionForDiagnostics() -> UInt64? {
        guard case .valid(let state)? = recordForDiagnostics() else { return nil }
        return state.lastKnownGood?.effectiveRevision
    }

    /// Display only, on the same terms. Nil when the record cannot be read.
    package func recordForDiagnostics() -> PolicyTrustStoreRecord? {
        try? readRecord()
    }

    private func readRecord() throws -> PolicyTrustStoreRecord {
        return try withDirectory { directoryDescriptor in
            let descriptor = openat(
                directoryDescriptor,
                Self.recordName,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT { return .absent }
                throw PolicyTrustStoreError.persistenceFailure
            }
            defer { _ = close(descriptor) }
            return try readRecord(from: descriptor)
        }
    }

    private func readRecord(from descriptor: Int32) throws -> PolicyTrustStoreRecord {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              status.st_size > 0,
              status.st_size <= Self.maximumFileBytes
        else {
            throw PolicyTrustStoreError.persistenceFailure
        }

        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: Self.maximumFileBytes)
        while true {
            let count = systemCalls.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw PolicyTrustStoreError.persistenceFailure }
            if count == 0 { break }
            guard bytes.count <= Self.maximumFileBytes - count else {
                return .corrupt
            }
            bytes.append(buffer, count: count)
        }
        do {
            return .valid(try Self.decode(bytes))
        } catch {
            return .corrupt
        }
    }

    private func persist(_ state: VerifiedPolicyState) throws {
        let bytes: Data
        do {
            bytes = try Self.encode(state)
        } catch {
            throw PolicyTrustStoreError.persistenceFailure
        }
        try withDirectory { directoryDescriptor in
            _ = unlinkat(directoryDescriptor, Self.temporaryName, 0)
            let descriptor = openat(
                directoryDescriptor,
                Self.temporaryName,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else { throw PolicyTrustStoreError.persistenceFailure }
            var published = false
            defer {
                _ = close(descriptor)
                if !published { _ = unlinkat(directoryDescriptor, Self.temporaryName, 0) }
            }
            guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
            else {
                throw PolicyTrustStoreError.persistenceFailure
            }
            try bytes.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(
                        descriptor,
                        buffer.baseAddress!.advanced(by: offset),
                        buffer.count - offset
                    )
                    guard count > 0 else { throw PolicyTrustStoreError.persistenceFailure }
                    offset += count
                }
            }
            guard systemCalls.fsync(descriptor) == 0,
                  lseek(descriptor, 0, SEEK_SET) == 0,
                  case .valid(let observed) = try readRecord(from: descriptor),
                  observed == state,
                  systemCalls.fsync(directoryDescriptor) == 0,
                  systemCalls.rename(directoryDescriptor, directoryDescriptor) == 0
            else {
                throw PolicyTrustStoreError.persistenceFailure
            }
            published = true
            // renameat is the transaction's irreversible commit point. A
            // directory-sync failure cannot truthfully be reported as an
            // uncommitted mutation after the replacement is already visible.
            _ = systemCalls.fsync(directoryDescriptor)
        }
    }

    private func withExclusiveLock<Result: Sendable>(
        _ body: () throws -> Result
    ) throws -> Result {
        try Self.processLock.withLock { _ in
            try withExclusiveLockUnlocked(body)
        }
    }

    private func withExclusiveLockUnlocked<Result: Sendable>(
        _ body: () throws -> Result
    ) throws -> Result {
        try withDirectory { directoryDescriptor in
            let descriptor = openat(
                directoryDescriptor,
                Self.lockName,
                O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else { throw PolicyTrustStoreError.persistenceFailure }
            defer { _ = close(descriptor) }
            var status = stat()
            guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
                  fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == expectedOwnerID,
                  status.st_gid == expectedGroupID,
                  (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
                  flock(descriptor, LOCK_EX) == 0
            else {
                throw PolicyTrustStoreError.persistenceFailure
            }
            defer { _ = flock(descriptor, LOCK_UN) }
            onLock?(descriptor)
            return try body()
        }
    }

    private func withDirectory<Result: Sendable>(_ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw PolicyTrustStoreError.persistenceFailure }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else {
            throw PolicyTrustStoreError.persistenceFailure
        }
        return try body(descriptor)
    }

    private static func encode(_ state: VerifiedPolicyState) throws -> Data {
        let record = try VerifiedPolicyStateCodec.encode(state)
        guard record.count <= VerifiedPolicyStateCodec.maximumRecordBytes,
              let length = UInt32(exactly: record.count)
        else {
            throw PolicyTrustStoreError.persistenceFailure
        }
        var body = magic
        body.append(UInt8((length >> 24) & 0xFF))
        body.append(UInt8((length >> 16) & 0xFF))
        body.append(UInt8((length >> 8) & 0xFF))
        body.append(UInt8(length & 0xFF))
        body.append(record)
        var result = body
        result.append(contentsOf: SHA256.hash(data: body))
        return result
    }

    private static func decode(_ data: Data) throws -> VerifiedPolicyState {
        let headerBytes = magic.count + MemoryLayout<UInt32>.size
        guard data.count >= headerBytes + digestBytes,
              data.prefix(magic.count) == magic
        else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }
        let digestOffset = data.count - digestBytes
        let body = data.prefix(digestOffset)
        guard Data(SHA256.hash(data: body)) == data.suffix(digestBytes) else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }
        let lengthOffset = magic.count
        let length = UInt32(data[lengthOffset]) << 24
            | UInt32(data[lengthOffset + 1]) << 16
            | UInt32(data[lengthOffset + 2]) << 8
            | UInt32(data[lengthOffset + 3])
        guard length <= VerifiedPolicyStateCodec.maximumRecordBytes,
              Int(length) == digestOffset - headerBytes
        else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }
        return try VerifiedPolicyStateCodec.decode(Data(data[headerBytes..<digestOffset]))
    }

}
