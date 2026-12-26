import BrewMDMProtocol
import Darwin
import Foundation

enum EndpointUpdatePOSIXIOError: Error, Equatable, Sendable {
    case persistence
    case lockAbsent
}

private func posixFlock(_ descriptor: Int32, _ operation: Int32) -> Int32 {
    flock(descriptor, operation)
}

struct EndpointUpdatePOSIXSyscalls: Sendable {
    let flock: @Sendable (Int32, Int32) -> Int32
    let read: @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int
    let write: @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    let fsync: @Sendable (Int32) -> Int32

    init(
        flock: @escaping @Sendable (Int32, Int32) -> Int32 = { posixFlock($0, $1) },
        read: @escaping @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int = { Darwin.read($0, $1, $2) },
        write: @escaping @Sendable (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) },
        fsync: @escaping @Sendable (Int32) -> Int32 = { Darwin.fsync($0) }
    ) {
        self.flock = flock
        self.read = read
        self.write = write
        self.fsync = fsync
    }

    static let live = Self()
}

enum EndpointUpdateDirectoryModePolicy: Sendable {
    /// Mode bits `0o777` must equal `0o700` (`S_IRWXU`).
    case ownerOnly
    /// Group and other write bits (`S_IWGRP | S_IWOTH`) must be clear.
    case noGroupOrOtherWrite
    /// Only directory type and owner/group identity are validated.
    case ownerAndGroupOnly
}

enum EndpointUpdateFileSizePolicy: Sendable {
    case any
    case empty
    case atMost(Int)
    case nonEmptyAtMost(Int)
    case exact(UInt64)

    func matches(_ size: off_t) -> Bool {
        switch self {
        case .any:
            return true
        case .empty:
            return size == 0
        case .atMost(let maximumBytes):
            return size >= 0 && size <= maximumBytes
        case .nonEmptyAtMost(let maximumBytes):
            return size > 0 && size <= maximumBytes
        case .exact(let expectedBytes):
            return size >= 0 && UInt64(size) == expectedBytes
        }
    }
}

struct EndpointUpdateFileSafetyPolicy: Sendable {
    let expectedOwnerID: uid_t
    let expectedGroupID: gid_t?
    let modeMask: mode_t
    let size: EndpointUpdateFileSizePolicy

    init(
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t?,
        modeMask: mode_t = S_IRWXU | S_IRWXG | S_IRWXO,
        size: EndpointUpdateFileSizePolicy
    ) {
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.modeMask = modeMask
        self.size = size
    }

    func matches(_ status: stat) -> Bool {
        guard (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == expectedOwnerID,
              (status.st_mode & modeMask) == (S_IRUSR | S_IWUSR),
              status.st_nlink == 1,
              size.matches(status.st_size)
        else {
            return false
        }
        if let expectedGroupID, status.st_gid != expectedGroupID {
            return false
        }
        return true
    }
}

enum EndpointUpdateLockFilePolicy: Sendable {
    /// Create with `O_CREAT | O_EXCL` (fixing owner and mode only on creation),
    /// else open existing, validate descriptor safety, then acquire `flock`.
    case createOrValidateExisting(EndpointUpdateFileSafetyPolicy)
    /// Open existing lock only without creating, re-owning, or re-moding.
    /// Throws `EndpointUpdatePOSIXIOError.lockAbsent` when `ENOENT`.
    case existingOnly(EndpointUpdateFileSafetyPolicy)
    /// Open with `O_CREAT`, ensure owner and `0o600` mode, then acquire `flock`.
    case createOrEnsureOwnership
}

struct EndpointUpdateDirectoryLockConfiguration: Sendable {
    let directory: String
    let lockName: String
    let expectedOwnerID: uid_t
    let expectedGroupID: gid_t
    let directoryMode: EndpointUpdateDirectoryModePolicy
    let lockFile: EndpointUpdateLockFilePolicy
}

enum EndpointUpdatePOSIXIO {
    static func openValidatedDirectory(
        _ directory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t?,
        modePolicy: EndpointUpdateDirectoryModePolicy
    ) throws -> Int32 {
        let descriptor = open(
            directory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard descriptor >= 0 else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              expectedGroupID.map({ status.st_gid == $0 }) ?? true,
              matchesDirectoryMode(status.st_mode, policy: modePolicy)
        else {
            _ = close(descriptor)
            throw EndpointUpdatePOSIXIOError.persistence
        }
        return descriptor
    }

    static func withExclusiveDirectoryLock<Result>(
        configuration: EndpointUpdateDirectoryLockConfiguration,
        syscalls: EndpointUpdatePOSIXSyscalls = .live,
        _ body: (Int32) throws -> Result
    ) throws -> Result {
        let directoryDescriptor = try openValidatedDirectory(
            configuration.directory,
            expectedOwnerID: configuration.expectedOwnerID,
            expectedGroupID: configuration.expectedGroupID,
            modePolicy: configuration.directoryMode
        )
        defer { _ = close(directoryDescriptor) }
        let lockDescriptor = try openValidatedLockFile(
            in: directoryDescriptor,
            configuration: configuration
        )
        defer { _ = close(lockDescriptor) }
        try acquireExclusiveLock(lockDescriptor, syscalls: syscalls)
        defer { _ = syscalls.flock(lockDescriptor, LOCK_UN) }
        return try body(directoryDescriptor)
    }

    static func acquireExclusiveLock(
        _ descriptor: Int32,
        syscalls: EndpointUpdatePOSIXSyscalls = .live
    ) throws {
        while syscalls.flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw EndpointUpdatePOSIXIOError.persistence
            }
        }
    }

    static func synchronize(
        _ descriptor: Int32,
        syscalls: EndpointUpdatePOSIXSyscalls
    ) throws {
        while syscalls.fsync(descriptor) != 0 {
            guard errno == EINTR else {
                throw EndpointUpdatePOSIXIOError.persistence
            }
        }
    }

    static func isSafeFile(
        _ descriptor: Int32,
        policy: EndpointUpdateFileSafetyPolicy
    ) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        return policy.matches(status)
    }

    static func validatedFileStatus(
        _ descriptor: Int32,
        policy: EndpointUpdateFileSafetyPolicy
    ) throws -> stat {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              policy.matches(status)
        else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        return status
    }

    static func validatedFileStatus(
        in directoryDescriptor: Int32,
        named name: String,
        policy: EndpointUpdateFileSafetyPolicy
    ) throws -> stat {
        var status = stat()
        guard fstatat(directoryDescriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0,
              policy.matches(status)
        else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        return status
    }

    static func removeSafeTemporaryByOpening(
        _ name: String,
        in directoryDescriptor: Int32,
        policy: EndpointUpdateFileSafetyPolicy,
        syscalls: EndpointUpdatePOSIXSyscalls = .live
    ) throws {
        let descriptor = openat(
            directoryDescriptor,
            name,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw EndpointUpdatePOSIXIOError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(descriptor, policy: policy),
              unlinkat(directoryDescriptor, name, 0) == 0
        else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        try synchronize(directoryDescriptor, syscalls: syscalls)
    }

    static func removeSafeTemporaryByStat(
        _ name: String,
        in directoryDescriptor: Int32,
        policy: EndpointUpdateFileSafetyPolicy
    ) throws {
        var status = stat()
        guard fstatat(directoryDescriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw EndpointUpdatePOSIXIOError.persistence
        }
        guard policy.matches(status),
              unlinkat(directoryDescriptor, name, 0) == 0
        else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
    }

    static func readOptionalFile(
        named name: String,
        in directoryDescriptor: Int32,
        policy: EndpointUpdateFileSafetyPolicy,
        maximumBytes: Int,
        syscalls: EndpointUpdatePOSIXSyscalls = .live
    ) throws -> Data? {
        let descriptor = openat(
            directoryDescriptor,
            name,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw EndpointUpdatePOSIXIOError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(descriptor, policy: policy) else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        return try readAll(descriptor, maximumBytes: maximumBytes, syscalls: syscalls)
    }

    static func readOptionalExactFile(
        named name: String,
        in directoryDescriptor: Int32,
        policy: EndpointUpdateFileSafetyPolicy,
        syscalls: EndpointUpdatePOSIXSyscalls = .live
    ) throws -> Data? {
        let descriptor = openat(
            directoryDescriptor,
            name,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw EndpointUpdatePOSIXIOError.persistence
        }
        defer { _ = close(descriptor) }
        let status = try validatedFileStatus(descriptor, policy: policy)
        guard let expectedSize = Int(exactly: status.st_size), expectedSize > 0 else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        return try readExact(descriptor, expectedSize: expectedSize, syscalls: syscalls)
    }

    static func readAll(
        _ descriptor: Int32,
        maximumBytes: Int,
        syscalls: EndpointUpdatePOSIXSyscalls = .live
    ) throws -> Data {
        guard maximumBytes > 0 else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        let chunkSize = min(maximumBytes, EndpointUpdateLimitsV1.outerIngressBytes)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = try buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else {
                    throw EndpointUpdatePOSIXIOError.persistence
                }
                return syscalls.read(descriptor, baseAddress, rawBuffer.count)
            }
            if count < 0, errno == EINTR { continue }
            guard count >= 0, count <= chunkSize else {
                throw EndpointUpdatePOSIXIOError.persistence
            }
            if count == 0 { return data }
            guard data.count <= maximumBytes - count else {
                throw EndpointUpdatePOSIXIOError.persistence
            }
            data.append(buffer, count: count)
        }
    }

    static func readExact(
        _ descriptor: Int32,
        expectedSize: Int,
        syscalls: EndpointUpdatePOSIXSyscalls = .live
    ) throws -> Data {
        guard expectedSize > 0 else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        var data = Data(count: expectedSize)
        var offset = 0
        while offset < expectedSize {
            let count = try data.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else {
                    throw EndpointUpdatePOSIXIOError.persistence
                }
                return syscalls.read(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0, count <= expectedSize - offset else {
                throw EndpointUpdatePOSIXIOError.persistence
            }
            offset += count
        }
        var trailing: UInt8 = 0
        var trailingCount = 0
        repeat {
            trailingCount = try withUnsafeMutableBytes(of: &trailing) { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else {
                    throw EndpointUpdatePOSIXIOError.persistence
                }
                return syscalls.read(descriptor, baseAddress, 1)
            }
        } while trailingCount < 0 && errno == EINTR
        guard trailingCount == 0 else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        return data
    }

    static func writeAll(
        _ data: Data,
        to descriptor: Int32,
        syscalls: EndpointUpdatePOSIXSyscalls = .live
    ) throws {
        if data.isEmpty { return }
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                throw EndpointUpdatePOSIXIOError.persistence
            }
            var offset = 0
            while offset < bytes.count {
                let count = syscalls.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0, count <= bytes.count - offset else {
                    throw EndpointUpdatePOSIXIOError.persistence
                }
                offset += count
            }
        }
    }

    private static func matchesDirectoryMode(
        _ mode: mode_t,
        policy: EndpointUpdateDirectoryModePolicy
    ) -> Bool {
        switch policy {
        case .ownerOnly:
            return (mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        case .noGroupOrOtherWrite:
            return (mode & (S_IWGRP | S_IWOTH)) == 0
        case .ownerAndGroupOnly:
            return true
        }
    }

    private static func openValidatedLockFile(
        in directoryDescriptor: Int32,
        configuration: EndpointUpdateDirectoryLockConfiguration
    ) throws -> Int32 {
        switch configuration.lockFile {
        case .createOrValidateExisting(let safetyPolicy):
            return try openOrCreateValidatedLockFile(
                in: directoryDescriptor,
                configuration: configuration,
                safetyPolicy: safetyPolicy
            )
        case .existingOnly(let safetyPolicy):
            let descriptor = openat(
                directoryDescriptor,
                configuration.lockName,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT {
                    throw EndpointUpdatePOSIXIOError.lockAbsent
                }
                throw EndpointUpdatePOSIXIOError.persistence
            }
            guard (try? isSafeFile(descriptor, policy: safetyPolicy)) == true else {
                _ = close(descriptor)
                throw EndpointUpdatePOSIXIOError.persistence
            }
            return descriptor
        case .createOrEnsureOwnership:
            let descriptor = openat(
                directoryDescriptor,
                configuration.lockName,
                O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else {
                throw EndpointUpdatePOSIXIOError.persistence
            }
            guard fchown(descriptor, configuration.expectedOwnerID, configuration.expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
            else {
                _ = close(descriptor)
                throw EndpointUpdatePOSIXIOError.persistence
            }
            return descriptor
        }
    }

    private static func openOrCreateValidatedLockFile(
        in directoryDescriptor: Int32,
        configuration: EndpointUpdateDirectoryLockConfiguration,
        safetyPolicy: EndpointUpdateFileSafetyPolicy
    ) throws -> Int32 {
        var createdLock = false
        var descriptor = openat(
            directoryDescriptor,
            configuration.lockName,
            O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        if descriptor >= 0 {
            createdLock = true
        } else if errno == EEXIST {
            descriptor = openat(
                directoryDescriptor,
                configuration.lockName,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
        }
        guard descriptor >= 0 else {
            throw EndpointUpdatePOSIXIOError.persistence
        }
        if createdLock {
            guard fchown(descriptor, configuration.expectedOwnerID, configuration.expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
            else {
                _ = close(descriptor)
                throw EndpointUpdatePOSIXIOError.persistence
            }
        }
        guard (try? isSafeFile(descriptor, policy: safetyPolicy)) == true else {
            _ = close(descriptor)
            throw EndpointUpdatePOSIXIOError.persistence
        }
        return descriptor
    }
}
