import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

package protocol BrewMDMDaemonPersistableSigningKey: DeviceIdentitySigningKey {
    var opaqueRepresentation: Data { get }
}

package final class DarwinBrewMDMDaemonDeviceIdentityKeyProvider: DeviceIdentityKeyProvider,
    @unchecked Sendable
{
    private static let productionDirectory = "/private/var/db/brewmdm"
    private static let keyName = "device-identity-key.v1"
    private static let temporaryName = ".device-identity-key.v1.tmp"
    private static let lockName = ".device-identity-key.v1.lock"

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let keyLoader: @Sendable (Data?) throws -> any BrewMDMDaemonPersistableSigningKey

    package init() {
        directory = Self.productionDirectory
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
        keyLoader = Self.loadOrCreateSecureEnclaveKey
    }

    package init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        keyLoader: @escaping @Sendable (Data?) throws
            -> any BrewMDMDaemonPersistableSigningKey
    ) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.keyLoader = keyLoader
    }

    package func loadOrCreateSigningKey() throws -> any DeviceIdentitySigningKey {
        do {
            return try withExclusiveLock {
                if let representation = try readRepresentation() {
                    return try checkedKey(from: representation)
                }
                let created = try checkedKey(from: nil)
                try persist(created.opaqueRepresentation)
                let reloaded = try checkedKey(from: readRequiredRepresentation())
                guard try created.publicKeyX963() == reloaded.publicKeyX963() else {
                    throw DeviceIdentityError.keyCreationFailed
                }
                return reloaded
            }
        } catch {
            throw DeviceIdentityError.keyCreationFailed
        }
    }

    private func checkedKey(from representation: Data?) throws
        -> any BrewMDMDaemonPersistableSigningKey
    {
        let key = try keyLoader(representation)
        guard key.backing == .secureEnclave,
              !key.opaqueRepresentation.isEmpty,
              key.opaqueRepresentation.count
                <= DeviceAuthenticationV2Limits.authenticationIngressBytes
        else {
            throw DeviceIdentityError.keyCreationFailed
        }
        return key
    }

    private func readRequiredRepresentation() throws -> Data {
        guard let representation = try readRepresentation() else {
            throw DeviceIdentityError.keyCreationFailed
        }
        return representation
    }

    private func readRepresentation() throws -> Data? {
        try withDirectory { directoryDescriptor in
            let descriptor = openat(
                directoryDescriptor,
                Self.keyName,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT { return nil }
                throw DeviceIdentityError.keyCreationFailed
            }
            defer { _ = close(descriptor) }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  status.st_mode & S_IFMT == S_IFREG,
                  status.st_uid == expectedOwnerID,
                  status.st_gid == expectedGroupID,
                  status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
                    == S_IRUSR | S_IWUSR,
                  status.st_size > 0,
                  status.st_size
                    <= DeviceAuthenticationV2Limits.authenticationIngressBytes
            else {
                throw DeviceIdentityError.keyCreationFailed
            }
            var representation = Data()
            var buffer = [UInt8](
                repeating: 0,
                count: DeviceAuthenticationV2Limits.authenticationIngressBytes
            )
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                guard count >= 0 else { throw DeviceIdentityError.keyCreationFailed }
                if count == 0 { break }
                guard representation.count
                    <= DeviceAuthenticationV2Limits.authenticationIngressBytes - count
                else {
                    throw DeviceIdentityError.keyCreationFailed
                }
                representation.append(buffer, count: count)
            }
            return representation
        }
    }

    private func persist(_ representation: Data) throws {
        try withDirectory { directoryDescriptor in
            if unlinkat(directoryDescriptor, Self.temporaryName, 0) != 0, errno != ENOENT {
                throw DeviceIdentityError.keyCreationFailed
            }
            let descriptor = openat(
                directoryDescriptor,
                Self.temporaryName,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
                    | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else { throw DeviceIdentityError.keyCreationFailed }
            var renamed = false
            defer {
                _ = close(descriptor)
                if !renamed { _ = unlinkat(directoryDescriptor, Self.temporaryName, 0) }
            }
            guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
            else {
                throw DeviceIdentityError.keyCreationFailed
            }
            try representation.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(
                        descriptor,
                        bytes.baseAddress!.advanced(by: offset),
                        bytes.count - offset
                    )
                    guard count > 0 else { throw DeviceIdentityError.keyCreationFailed }
                    offset += count
                }
            }
            guard fsync(descriptor) == 0,
                  renameatx_np(
                    directoryDescriptor,
                    Self.temporaryName,
                    directoryDescriptor,
                    Self.keyName,
                    UInt32(RENAME_EXCL)
                  ) == 0,
                  fsync(directoryDescriptor) == 0
            else {
                throw DeviceIdentityError.keyCreationFailed
            }
            renamed = true
        }
    }

    private func withExclusiveLock<Result>(_ body: () throws -> Result) throws -> Result {
        try withDirectory { directoryDescriptor in
            let descriptor = openat(
                directoryDescriptor,
                Self.lockName,
                O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else { throw DeviceIdentityError.keyCreationFailed }
            defer { _ = close(descriptor) }
            var status = stat()
            guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
                  fstat(descriptor, &status) == 0,
                  status.st_mode & S_IFMT == S_IFREG,
                  status.st_uid == expectedOwnerID,
                  status.st_gid == expectedGroupID,
                  status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
                    == S_IRUSR | S_IWUSR
            else {
                throw DeviceIdentityError.keyCreationFailed
            }
            while flock(descriptor, LOCK_EX) != 0 {
                guard errno == EINTR else { throw DeviceIdentityError.keyCreationFailed }
            }
            defer { _ = flock(descriptor, LOCK_UN) }
            return try body()
        }
    }

    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = open(
            directory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard descriptor >= 0 else { throw DeviceIdentityError.keyCreationFailed }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & S_IFMT == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO) == S_IRWXU
        else {
            throw DeviceIdentityError.keyCreationFailed
        }
        return try body(descriptor)
    }

    private static func loadOrCreateSecureEnclaveKey(_ representation: Data?) throws
        -> any BrewMDMDaemonPersistableSigningKey
    {
        do {
            let key: SecureEnclave.P256.Signing.PrivateKey
            if let representation {
                key = try SecureEnclave.P256.Signing.PrivateKey(
                    dataRepresentation: representation
                )
            } else {
                key = try SecureEnclave.P256.Signing.PrivateKey()
            }
            return BrewMDMDaemonSecureEnclaveSigningKey(key: key)
        } catch {
            throw DeviceIdentityError.keyCreationFailed
        }
    }
}

private final class BrewMDMDaemonSecureEnclaveSigningKey:
    BrewMDMDaemonPersistableSigningKey, CustomReflectable, @unchecked Sendable
{
    let backing = DeviceIdentityKeyBacking.secureEnclave
    private let key: SecureEnclave.P256.Signing.PrivateKey

    init(key: SecureEnclave.P256.Signing.PrivateKey) {
        self.key = key
    }

    var opaqueRepresentation: Data { key.dataRepresentation }

    func publicKeyX963() throws -> Data {
        let representation = key.publicKey.x963Representation
        guard representation.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              representation.first == 0x04
        else {
            throw DeviceIdentityError.publicKeyUnavailable
        }
        return representation
    }

    func sign(_ message: Data) throws -> Data {
        do {
            return try key.signature(for: message).rawRepresentation
        } catch {
            throw DeviceIdentityError.signingFailed
        }
    }

    var customMirror: Mirror {
        Mirror(self, children: ["backing": "secure-enclave"], displayStyle: .class)
    }
}
