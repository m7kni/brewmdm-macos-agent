import BrewMDMEnrollmentTransport
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

package struct BrewMDMEnrollmentBinding: Equatable, Sendable {
    package let origin: String
    package let instanceID: String
    package let deviceID: String
    package let keyID: String
    package let keyFingerprint: Data

    package init(
        origin: String,
        instanceID: String,
        deviceID: String,
        keyID: String,
        keyFingerprint: Data
    ) throws {
        guard let originURL = URL(string: origin),
              originURL.absoluteString == origin,
              (try? EnrollmentOrigin(originURL)) != nil,
              Self.isCanonicalUUID(instanceID),
              Self.isCanonicalUUID(deviceID),
              Self.isCanonicalUUID(keyID),
              keyFingerprint.count == DeviceAuthenticationV2Limits.digestBytes
        else {
            throw BrewMDMEnrollmentBindingError.invalid
        }
        self.origin = origin
        self.instanceID = instanceID
        self.deviceID = deviceID
        self.keyID = keyID
        self.keyFingerprint = keyFingerprint
    }

    private static func isCanonicalUUID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }
}

package enum BrewMDMEnrollmentBindingError: Error, Equatable, Sendable {
    case absent
    case invalid
    case corrupt
    case unsafeRecord
    case conflict
    case persistence
}

package protocol BrewMDMEnrollmentBindingStoring: Sendable {
    func read() throws -> BrewMDMEnrollmentBinding
    func persist(_ binding: BrewMDMEnrollmentBinding) throws
}

package final class DarwinBrewMDMEnrollmentBindingStore: BrewMDMEnrollmentBindingStoring,
    @unchecked Sendable
{
    private static let productionDirectory = "/private/var/db/brewmdm"
    private static let bindingName = "enrollment-binding.v1"
    private static let temporaryName = ".enrollment-binding.v1.tmp"
    private static let lockName = ".enrollment-binding.v1.lock"
    private static let magic = Data([0x42, 0x4d, 0x42, 0x01])

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t

    package init() {
        directory = Self.productionDirectory
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
    }

    package init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t
    ) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
    }

    package func read() throws -> BrewMDMEnrollmentBinding {
        try withDirectory { directory in
            let descriptor = openat(
                directory,
                Self.bindingName,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT { throw BrewMDMEnrollmentBindingError.absent }
                throw BrewMDMEnrollmentBindingError.unsafeRecord
            }
            defer { _ = close(descriptor) }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == expectedOwnerID,
                  status.st_gid == expectedGroupID,
                  (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO))
                    == S_IRUSR | S_IWUSR,
                  status.st_size > 0,
                  status.st_size <= DeviceAuthenticationV2Limits.authenticationIngressBytes
            else {
                throw BrewMDMEnrollmentBindingError.unsafeRecord
            }
            var data = Data()
            var buffer = [UInt8](
                repeating: 0,
                count: DeviceAuthenticationV2Limits.authenticationIngressBytes
            )
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                guard count >= 0 else { throw BrewMDMEnrollmentBindingError.persistence }
                if count == 0 { break }
                guard data.count <= DeviceAuthenticationV2Limits.authenticationIngressBytes - count
                else {
                    throw BrewMDMEnrollmentBindingError.corrupt
                }
                data.append(buffer, count: count)
            }
            return try Self.decode(data)
        }
    }

    package func persist(_ binding: BrewMDMEnrollmentBinding) throws {
        try withExclusiveLock {
            do {
                let current = try read()
                guard current == binding else { throw BrewMDMEnrollmentBindingError.conflict }
                return
            } catch BrewMDMEnrollmentBindingError.absent {
                // The immutable binding may be created once below.
            }

            let data = try Self.encode(binding)
            try withDirectory { directory in
                let descriptor = openat(
                    directory,
                    Self.temporaryName,
                    O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
                        | O_RESOLVE_BENEATH,
                    S_IRUSR | S_IWUSR
                )
                guard descriptor >= 0 else { throw BrewMDMEnrollmentBindingError.persistence }
                var renamed = false
                defer {
                    _ = close(descriptor)
                    if !renamed { _ = unlinkat(directory, Self.temporaryName, 0) }
                }
                guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                      fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
                else {
                    throw BrewMDMEnrollmentBindingError.persistence
                }
                try data.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let written = Darwin.write(
                            descriptor,
                            bytes.baseAddress!.advanced(by: offset),
                            bytes.count - offset
                        )
                        guard written > 0 else {
                            throw BrewMDMEnrollmentBindingError.persistence
                        }
                        offset += written
                    }
                }
                guard fsync(descriptor) == 0,
                      renameatx_np(
                        directory,
                        Self.temporaryName,
                        directory,
                        Self.bindingName,
                        UInt32(RENAME_EXCL)
                      ) == 0,
                      fsync(directory) == 0
                else {
                    throw BrewMDMEnrollmentBindingError.persistence
                }
                renamed = true
            }
            guard try read() == binding else {
                throw BrewMDMEnrollmentBindingError.persistence
            }
        }
    }

    private func withExclusiveLock<Result>(_ body: () throws -> Result) throws -> Result {
        try withDirectory { directory in
            let descriptor = openat(
                directory,
                Self.lockName,
                O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else { throw BrewMDMEnrollmentBindingError.persistence }
            defer { _ = close(descriptor) }
            var status = stat()
            guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
                  fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == expectedOwnerID,
                  status.st_gid == expectedGroupID,
                  (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO))
                    == S_IRUSR | S_IWUSR,
                  flock(descriptor, LOCK_EX) == 0
            else {
                throw BrewMDMEnrollmentBindingError.unsafeRecord
            }
            return try body()
        }
    }

    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = open(
            directory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard descriptor >= 0 else { throw BrewMDMEnrollmentBindingError.unsafeRecord }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else {
            throw BrewMDMEnrollmentBindingError.unsafeRecord
        }
        return try body(descriptor)
    }

    private static func encode(_ binding: BrewMDMEnrollmentBinding) throws -> Data {
        var body = magic
        try append(binding.origin, to: &body)
        try append(binding.instanceID, to: &body)
        try append(binding.deviceID, to: &body)
        try append(binding.keyID, to: &body)
        try append(binding.keyFingerprint, to: &body)
        var result = body
        result.append(contentsOf: SHA256.hash(data: body))
        return result
    }

    private static func decode(_ data: Data) throws -> BrewMDMEnrollmentBinding {
        guard data.count >= magic.count + DeviceAuthenticationV2Limits.digestBytes else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        let digestStart = data.count - DeviceAuthenticationV2Limits.digestBytes
        let body = data.prefix(digestStart)
        let digest = data.suffix(DeviceAuthenticationV2Limits.digestBytes)
        guard Data(SHA256.hash(data: body)) == digest else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        var index = 0
        guard try take(magic.count, from: body, index: &index) == magic else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        guard let origin = String(data: try takeField(from: body, index: &index), encoding: .utf8),
              let instanceID = String(
                data: try takeField(from: body, index: &index),
                encoding: .utf8
              ),
              let deviceID = String(
                data: try takeField(from: body, index: &index),
                encoding: .utf8
              ),
              let keyID = String(data: try takeField(from: body, index: &index), encoding: .utf8)
        else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        let fingerprint = try takeField(from: body, index: &index)
        guard index == body.count else { throw BrewMDMEnrollmentBindingError.corrupt }
        do {
            return try BrewMDMEnrollmentBinding(
                origin: origin,
                instanceID: instanceID,
                deviceID: deviceID,
                keyID: keyID,
                keyFingerprint: fingerprint
            )
        } catch {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
    }

    private static func append(_ value: String, to data: inout Data) throws {
        try append(Data(value.utf8), to: &data)
    }

    private static func append(_ value: Data, to data: inout Data) throws {
        guard value.count <= Int(UInt16.max) else {
            throw BrewMDMEnrollmentBindingError.invalid
        }
        var length = UInt16(value.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(value)
    }

    private static func takeField(
        from data: Data.SubSequence,
        index: inout Int
    ) throws -> Data {
        let lengthBytes = try take(MemoryLayout<UInt16>.size, from: data, index: &index)
        let length = lengthBytes.withUnsafeBytes { pointer in
            Int(pointer.loadUnaligned(as: UInt16.self).bigEndian)
        }
        return try take(length, from: data, index: &index)
    }

    private static func take(
        _ count: Int,
        from data: Data.SubSequence,
        index: inout Int
    ) throws -> Data {
        guard count >= 0, index <= data.count, count <= data.count - index else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        defer { index += count }
        let start = data.index(data.startIndex, offsetBy: index)
        return Data(data[start..<data.index(start, offsetBy: count)])
    }
}
