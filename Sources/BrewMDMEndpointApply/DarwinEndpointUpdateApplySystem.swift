import BrewMDMEndpointUpdate
import BrewMDMProtocol
import Darwin
import Foundation

package final class DarwinEndpointUpdateApplyLockHandle:
    EndpointUpdateApplyLockHandle,
    @unchecked Sendable
{
    private var descriptor: Int32

    fileprivate init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
        descriptor = -1
    }
}

package struct DarwinEndpointUpdateApplySystem: EndpointUpdateApplySystem, Sendable {
    private static let lockName = ".endpoint-update-apply-v1.lock"

    private let rootDirectory: String
    private let fixedPackagePath: String
    private let daemonInfoPath: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t

    package init() {
        rootDirectory = EndpointUpdateApplyPaths.rootDirectory
        fixedPackagePath = EndpointUpdateApplyPaths.fixedPackage
        daemonInfoPath = EndpointUpdateApplyPaths.daemonInfo
        expectedOwnerID = 0
        expectedGroupID = 0
    }

    package init(
        testDirectory: String,
        daemonInfoPath: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t
    ) {
        rootDirectory = testDirectory
        fixedPackagePath = testDirectory + "/endpoint-update-apply-v1.pkg"
        self.daemonInfoPath = daemonInfoPath
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
    }

    package func effectiveUserID() -> uid_t {
        geteuid()
    }

    package func acquireExclusiveLock() throws -> any EndpointUpdateApplyLockHandle {
        let directoryDescriptor = try openRootDirectory()
        defer { _ = close(directoryDescriptor) }
        var createdLock = false
        var descriptor = openat(
            directoryDescriptor,
            Self.lockName,
            O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        if descriptor >= 0 {
            createdLock = true
        } else if errno == EEXIST {
            descriptor = openat(
                directoryDescriptor,
                Self.lockName,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
        }
        guard descriptor >= 0 else { throw EndpointUpdateApplyError.persistence }
        guard (!createdLock
                || (fchown(descriptor, expectedOwnerID, expectedGroupID) == 0
                    && fchmod(descriptor, S_IRUSR | S_IWUSR) == 0)),
              try isSafeFile(descriptor, expectedSize: 0),
              lockExclusively(descriptor)
        else {
            _ = close(descriptor)
            throw EndpointUpdateApplyError.persistence
        }
        return DarwinEndpointUpdateApplyLockHandle(descriptor: descriptor)
    }

    package func installedReleaseVersion() throws -> String {
        let descriptor = open(daemonInfoPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw EndpointUpdateApplyError.persistence }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IWGRP | S_IWOTH)) == 0,
              status.st_nlink == 1,
              status.st_size > 0,
              status.st_size <= EndpointUpdateLimitsV1.outerIngressBytes
        else {
            throw EndpointUpdateApplyError.persistence
        }
        let data = try readAll(descriptor, maximumBytes: EndpointUpdateLimitsV1.outerIngressBytes)
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
              let version = plist["BrewMDMEndpointUpdateReleaseVersion"] as? String,
              !version.isEmpty,
              version.utf8.count <= EndpointUpdateLimitsV1.releaseVersionUtf8Bytes
        else {
            throw EndpointUpdateApplyError.persistence
        }
        return version
    }

    package func copyVerifiedPackage(
        _ data: Data,
        to path: String
    ) throws -> EndpointUpdatePackageFile {
        guard path == fixedPackagePath,
              !data.isEmpty,
              data.count <= EndpointUpdateLimitsV1.maximumPackageSizeBytes
        else {
            throw EndpointUpdateApplyError.persistence
        }
        let directoryDescriptor = try openRootDirectory()
        defer { _ = close(directoryDescriptor) }
        let packageName = URL(fileURLWithPath: fixedPackagePath).lastPathComponent
        try removeSafeExistingPackage(
            named: packageName,
            directoryDescriptor: directoryDescriptor
        )
        let descriptor = openat(
            directoryDescriptor,
            packageName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw EndpointUpdateApplyError.persistence }
        defer { _ = close(descriptor) }
        guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
              try isSafeFile(descriptor, expectedSize: 0)
        else {
            throw EndpointUpdateApplyError.persistence
        }
        try writeAll(data, descriptor: descriptor)
        guard fsync(descriptor) == 0,
              fsync(directoryDescriptor) == 0
        else {
            throw EndpointUpdateApplyError.persistence
        }
        guard try isSafeFile(descriptor, expectedSize: data.count) else {
            throw EndpointUpdateApplyError.persistence
        }
        return EndpointUpdatePackageFile(
            url: URL(fileURLWithPath: fixedPackagePath),
            size: UInt64(data.count)
        )
    }

    package func spawn(_ invocation: EndpointUpdateInstallerInvocation) throws -> Int32 {
        guard invocation == EndpointUpdateInstallerInvocation(
            executablePath: "/usr/sbin/installer",
            arguments: ["-pkg", fixedPackagePath, "-target", "/"],
            environment: ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        ) else {
            throw EndpointUpdateApplyError.rejected
        }
        var processIdentifier: pid_t = 0
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw EndpointUpdateApplyError.persistence
        }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        ) == 0 else {
            throw EndpointUpdateApplyError.persistence
        }
        let arguments = [invocation.executablePath] + invocation.arguments
        let spawnResult = withMutableCStringArray(arguments) { argumentPointers in
            withMutableCStringArray(invocation.environment) { environmentPointers in
                posix_spawn(
                    &processIdentifier,
                    invocation.executablePath,
                    nil,
                    &attributes,
                    argumentPointers,
                    environmentPointers
                )
            }
        }
        guard spawnResult == 0 else { throw EndpointUpdateApplyError.persistence }
        var status: Int32 = 0
        var waitResult: pid_t
        repeat {
            waitResult = waitpid(processIdentifier, &status, 0)
        } while waitResult < 0 && errno == EINTR
        guard waitResult == processIdentifier else { throw EndpointUpdateApplyError.persistence }
        let signal = status & 0x7f
        guard signal == 0 else { return 128 + signal }
        return (status >> 8) & 0xff
    }

    private func openRootDirectory() throws -> Int32 {
        let descriptor = open(
            rootDirectory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard descriptor >= 0 else { throw EndpointUpdateApplyError.persistence }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else {
            _ = close(descriptor)
            throw EndpointUpdateApplyError.persistence
        }
        return descriptor
    }

    private func removeSafeExistingPackage(
        named name: String,
        directoryDescriptor: Int32
    ) throws {
        let descriptor = openat(
            directoryDescriptor,
            name,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw EndpointUpdateApplyError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(descriptor, expectedSize: nil),
              unlinkat(directoryDescriptor, name, 0) == 0,
              fsync(directoryDescriptor) == 0
        else {
            throw EndpointUpdateApplyError.persistence
        }
    }

    private func isSafeFile(_ descriptor: Int32, expectedSize: Int?) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw EndpointUpdateApplyError.persistence
        }
        return (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            && status.st_nlink == 1
            && status.st_size >= 0
            && status.st_size <= EndpointUpdateLimitsV1.maximumPackageSizeBytes
            && (expectedSize.map { status.st_size == $0 } ?? true)
    }

    private func lockExclusively(_ descriptor: Int32) -> Bool {
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { return false }
        }
        return true
    }

    private func readAll(_ descriptor: Int32, maximumBytes: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(maximumBytes, EndpointUpdateLimitsV1.outerIngressBytes))
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw EndpointUpdateApplyError.persistence }
            if count == 0 { return data }
            guard data.count <= maximumBytes - count else {
                throw EndpointUpdateApplyError.persistence
            }
            data.append(buffer, count: count)
        }
    }

    private func writeAll(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                throw EndpointUpdateApplyError.persistence
            }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw EndpointUpdateApplyError.persistence }
                offset += count
            }
        }
    }
}

private func withMutableCStringArray<Result>(
    _ strings: [String],
    _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Result
) -> Result {
    let pointers = strings.map { strdup($0) }
    defer { pointers.forEach { free($0) } }
    var terminated: [UnsafeMutablePointer<CChar>?] = pointers + [nil]
    return terminated.withUnsafeMutableBufferPointer { buffer in
        body(buffer.baseAddress!)
    }
}
