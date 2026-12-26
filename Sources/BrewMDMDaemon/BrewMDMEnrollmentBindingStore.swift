import BrewMDMDeviceIdentity
import BrewMDMEnrollmentTransport
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import CryptoKit
import Darwin
import Foundation

package struct BrewMDMEnrollmentBinding: Equatable, Sendable {
    package let origin: String
    package let instanceID: String
    package let deviceID: String
    package let keyID: String
    package let keyFingerprint: Data
    package let deviceAuthorityVersion: UInt64
    package let expectedPolicyKeyEpoch: UInt64?
    package let platform: String
    package let homebrewPrefix: String
    package let approvalProvenance: EnrollmentApprovalProvenance
    private(set) var bindingV5: DeviceEnrollmentBindingV5?

    init(_ value: DeviceEnrollmentBindingV5) throws {
        guard let source = DeviceEnrollmentApprovalSourceV5(rawValue: value.approvalSource),
              source.rawValue.utf8.elementsEqual(value.approvalSource.utf8)
        else {
            throw BrewMDMEnrollmentBindingError.invalid
        }
        let approvalProvenance: EnrollmentApprovalProvenance
        switch source {
        case .interactive: approvalProvenance = .interactive
        case .preauthorized: approvalProvenance = .organisationalAuthorisation
        }
        try self.init(
            origin: value.origin, instanceID: value.instanceId, deviceID: value.deviceId, keyID: value.keyId,
            keyFingerprint: DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                value.deviceKeyFingerprint, expectedByteCount: DeviceAuthenticationV2Limits.digestBytes),
            deviceAuthorityVersion: value.deviceAuthorityVersion, expectedPolicyKeyEpoch: value.expectedPolicyKeyEpoch,
            platform: value.platform, homebrewPrefix: value.homebrewPrefix,
            approvalProvenance: approvalProvenance
        )
        bindingV5 = value
    }

    // The enrollment receipt fixes lower bounds, not perpetual equality. The
    // verified lifecycle and policy-trust state machines may advance their
    // active versions, but this immutable commitment can never lower them.

    package init(
        origin: String,
        instanceID: String,
        deviceID: String,
        keyID: String,
        keyFingerprint: Data,
        deviceAuthorityVersion: UInt64,
        expectedPolicyKeyEpoch: UInt64?,
        platform: String,
        homebrewPrefix: String,
        approvalProvenance: EnrollmentApprovalProvenance = .interactive
    ) throws {
        let platformPrefixIsValid = (try? EnrollmentPlatformPrefixBinding(
            platform: platform,
            homebrewPrefix: homebrewPrefix
        )) != nil
        guard let originURL = URL(string: origin),
              originURL.absoluteString == origin,
              (try? EnrollmentOrigin(originURL)) != nil,
              Self.isCanonicalUUID(instanceID),
              Self.isCanonicalUUID(deviceID),
              Self.isCanonicalUUID(keyID),
              keyFingerprint.count == DeviceAuthenticationV2Limits.digestBytes,
              deviceAuthorityVersion >= DeviceEnrollmentCommitmentV1Limits.minimumPositiveInteger,
              deviceAuthorityVersion <= DeviceEnrollmentCommitmentV1Limits.maximumSafeInteger,
              (expectedPolicyKeyEpoch.map {
                $0 >= DeviceEnrollmentCommitmentV1Limits.minimumPositiveInteger
                    && $0 <= DeviceEnrollmentCommitmentV1Limits.maximumSafeInteger
              } ?? true),
              platformPrefixIsValid
        else {
            throw BrewMDMEnrollmentBindingError.invalid
        }
        self.origin = origin
        self.instanceID = instanceID
        self.deviceID = deviceID
        self.keyID = keyID
        self.keyFingerprint = keyFingerprint
        self.deviceAuthorityVersion = deviceAuthorityVersion
        self.expectedPolicyKeyEpoch = expectedPolicyKeyEpoch
        self.platform = platform
        self.homebrewPrefix = homebrewPrefix
        self.approvalProvenance = approvalProvenance
    }

    package func validatedPlatformPrefix() throws -> EnrollmentPlatformPrefixBinding {
        do {
            return try EnrollmentPlatformPrefixBinding(
                platform: platform,
                homebrewPrefix: homebrewPrefix
            )
        } catch {
            throw BrewMDMEnrollmentBindingError.invalid
        }
    }

    package func policyBootstrapAuthority() throws -> PolicyBootstrapAuthority {
        guard let expectedPolicyKeyEpoch else {
            throw BrewMDMEnrollmentBindingError.policyTrustUnavailable
        }
        return PolicyBootstrapAuthority(
            instanceId: instanceID,
            deviceId: deviceID,
            activeDeviceKeyFingerprint: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                keyFingerprint
            ),
            deviceAuthorityVersion: deviceAuthorityVersion,
            canonicalOrigin: origin,
            expectedPolicyKeyEpoch: expectedPolicyKeyEpoch
        )
    }

    package func versionLockReceiptIdentity() throws -> VersionLockReceiptIdentity {
        try VersionLockReceiptIdentity(
            instanceID: instanceID, deviceID: deviceID, keyID: keyID,
            keyFingerprint: keyFingerprint, deviceAuthorityVersion: deviceAuthorityVersion
        )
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
    case policyTrustUnavailable
}

package protocol BrewMDMEnrollmentBindingStoring: Sendable {
    func signingMessage(for binding: BrewMDMEnrollmentBinding) throws -> Data
    func read(verifyingWith publicKeyX963: Data) throws -> BrewMDMEnrollmentBinding
    func persist(
        _ binding: BrewMDMEnrollmentBinding,
        signature: Data,
        verifyingWith publicKeyX963: Data
    ) throws
}

package extension BrewMDMEnrollmentBindingStoring {
    func signingMessage(for binding: BrewMDMEnrollmentBinding) throws -> Data {
        try DarwinBrewMDMEnrollmentBindingStore.signingMessage(for: binding)
    }
}

package final class DarwinBrewMDMEnrollmentBindingStore: BrewMDMEnrollmentBindingStoring,
    Sendable
{
    private static let productionDirectory = "/private/var/db/brewmdm"
    private static let bindingName = "enrollment-binding.v4"
    private static let bindingNameV5 = "enrollment-binding.v5"
    private static let legacyV3BindingName = "enrollment-binding.v3"
    private static let legacyV2BindingName = "enrollment-binding.v2"
    private static let legacyV1BindingName = "enrollment-binding.v1"
    private static let temporaryName = ".enrollment-binding.v4.tmp"
    private static let lockName = ".enrollment-binding.v4.lock"
    private static let magic = Data([0x42, 0x4d, 0x42, 0x04])
    private static let legacyV3Magic = Data([0x42, 0x4d, 0x42, 0x03])
    private static let legacyV2Magic = Data([0x42, 0x4d, 0x42, 0x02])
    private static let bindingSignatureDomain =
        Data("brewmdm/enrollment-binding/v4".utf8) + Data([0])
    private static let signatureBytes = DeviceAuthenticationV2Limits.signatureBytes

    private let directory: String
    private let configuration: (any BrewMDMEnrollmentConfigurationReading)?
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let containmentGate: DarwinHomebrewContainmentInvocationGate
    private let onBindingLock: (@Sendable (Int32) -> Void)?

    package init() {
        directory = Self.productionDirectory
        configuration = DarwinBrewMDMEnrollmentConfigurationReader()
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
        containmentGate = DarwinHomebrewContainmentInvocationGate()
        onBindingLock = nil
    }

    package init(
        testDirectory: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        configuration: (any BrewMDMEnrollmentConfigurationReading)? = nil,
        onBindingLock: (@Sendable (Int32) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.onBindingLock = onBindingLock
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        containmentGate = DarwinHomebrewContainmentInvocationGate(
            testDirectory: testDirectory, expectedOwnerID: expectedOwnerID, expectedGroupID: expectedGroupID
        )
    }

    /// Containment, then the existing binding writer lock, then local disk I/O.
    /// The synchronous callback cannot suspend while either descriptor is held.
    func withScriptBootstrapBinding<Value>(
        verifyingWith publicKeyX963: Data,
        _ body: (BrewMDMEnrollmentBinding, String) throws -> Value
    ) throws -> Value {
        let containment = try containmentGate.acquire()
        defer { containment.release() }
        return try withExclusiveLock(nonblocking: true) {
            try body(read(verifyingWith: publicKeyX963), directory)
        }
    }

    package func read(verifyingWith publicKeyX963: Data) throws -> BrewMDMEnrollmentBinding {
        try withDirectory { directory in
            let isV5 = try Self.entryExists(Self.bindingNameV5, directory: directory)
            if isV5, try Self.entryExists(Self.bindingName, directory: directory) {
                throw BrewMDMEnrollmentBindingError.conflict
            }
            let limit = isV5 ? DeviceEnrollmentBindingV5Limits.recordBytes : DeviceAuthenticationV2Limits.authenticationIngressBytes
            let descriptor = openat(
                directory,
                isV5 ? Self.bindingNameV5 : Self.bindingName,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT, !isV5 {
                    guard try !Self.entryExists(
                        Self.legacyV1BindingName,
                        directory: directory
                    ) else {
                        throw BrewMDMEnrollmentBindingError.unsafeRecord
                    }
                    if try Self.entryExists(Self.legacyV2BindingName, directory: directory) {
                        try validateLegacyV2(directory: directory)
                    }
                    if try Self.entryExists(Self.legacyV3BindingName, directory: directory) {
                        try validateLegacyV3(directory: directory)
                    }
                    throw BrewMDMEnrollmentBindingError.absent
                }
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
                  status.st_size <= limit
            else {
                throw BrewMDMEnrollmentBindingError.unsafeRecord
            }
            let size = Int(status.st_size)
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: size)
            while data.count < size {
                let count = Darwin.read(descriptor, &buffer, size - data.count)
                guard count >= 0 else { throw BrewMDMEnrollmentBindingError.persistence }
                guard count > 0 else { throw BrewMDMEnrollmentBindingError.corrupt }
                data.append(buffer, count: count)
            }
            guard fstat(descriptor, &status) == 0, status.st_size == size else {
                throw BrewMDMEnrollmentBindingError.corrupt
            }
            if isV5 {
                let configuredOrigin: String?
                do {
                    configuredOrigin = try configuration?.read().origin.url.absoluteString
                } catch is BrewMDMEnrollmentNotConfigured {
                    configuredOrigin = nil
                } catch let error as BrewMDMEnrollmentConfigurationError {
                    throw error
                } catch {
                    throw BrewMDMEnrollmentConfigurationError.invalid
                }
                do {
                    let origin: String
                    if let configuredOrigin {
                        origin = configuredOrigin
                    } else {
                        guard data.count > Self.signatureBytes else {
                            throw BrewMDMEnrollmentBindingError.corrupt
                        }
                        origin = try DeviceEnrollmentBindingProtocolV5
                            .parseSignedBytes(Data(data.dropLast(Self.signatureBytes))).origin
                    }
                    let value = try DeviceEnrollmentBindingProtocolV5.openRecord(
                        data, publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKeyX963),
                        context: .init(origin: origin, platform: "macos",
                                       deviceIdentityCustody: DeviceIdentityKeyBacking.systemKeychainRootHelper.rawValue)
                    )
                    return try BrewMDMEnrollmentBinding(value)
                } catch {
                    throw BrewMDMEnrollmentBindingError.corrupt
                }
            }
            return try Self.decode(data, verifyingWith: publicKeyX963)
        }
    }

    package func persist(
        _ binding: BrewMDMEnrollmentBinding,
        signature: Data,
        verifyingWith publicKeyX963: Data
    ) throws {
        _ = try binding.validatedPlatformPrefix()
        try withExclusiveLock {
            do {
                _ = try read(verifyingWith: publicKeyX963)
                throw BrewMDMEnrollmentBindingError.conflict
            } catch BrewMDMEnrollmentBindingError.absent {
                // The immutable binding may be created once below.
            }

            let data = try Self.encode(
                binding,
                signature: signature,
                verifyingWith: publicKeyX963
            )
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
                        binding.bindingV5 == nil ? Self.bindingName : Self.bindingNameV5,
                        UInt32(RENAME_EXCL)
                      ) == 0,
                      fsync(directory) == 0
                else {
                    throw BrewMDMEnrollmentBindingError.persistence
                }
                renamed = true
            }
            guard try read(verifyingWith: publicKeyX963) == binding else {
                throw BrewMDMEnrollmentBindingError.persistence
            }
        }
    }

    private func withExclusiveLock<Result>(
        nonblocking: Bool = false, _ body: () throws -> Result
    ) throws -> Result {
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
                  flock(descriptor, nonblocking ? LOCK_EX | LOCK_NB : LOCK_EX) == 0
            else {
                throw BrewMDMEnrollmentBindingError.unsafeRecord
            }
            // A child between fork and exec may still have a copy when the next
            // bootstrap check tries to take the lock without waiting.
            defer { _ = flock(descriptor, LOCK_UN) }
            onBindingLock?(descriptor)
            return try body()
        }
    }

    private func validateLegacyV2(directory: Int32) throws {
        let descriptor = openat(
            directory,
            Self.legacyV2BindingName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else { throw BrewMDMEnrollmentBindingError.unsafeRecord }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              status.st_size > 0,
              status.st_size <= DeviceAuthenticationV2Limits.authenticationIngressBytes
        else {
            throw BrewMDMEnrollmentBindingError.unsafeRecord
        }
        let data = try Self.readBoundedRecord(descriptor)
        try Self.validateLegacyV2Encoding(data)
    }

    private func validateLegacyV3(directory: Int32) throws {
        let descriptor = openat(
            directory,
            Self.legacyV3BindingName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else { throw BrewMDMEnrollmentBindingError.unsafeRecord }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              status.st_size > 0,
              status.st_size <= DeviceAuthenticationV2Limits.authenticationIngressBytes
        else {
            throw BrewMDMEnrollmentBindingError.unsafeRecord
        }
        try Self.validateLegacyV3Encoding(Self.readBoundedRecord(descriptor))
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

    package static func signingMessage(for binding: BrewMDMEnrollmentBinding) throws -> Data {
        if let value = binding.bindingV5 {
            return try DeviceEnrollmentBindingProtocolV5.buildSignedBytes(value)
        }
        return bindingSignatureDomain + (try encodeBody(binding))
    }

    private static func encode(
        _ binding: BrewMDMEnrollmentBinding,
        signature: Data,
        verifyingWith publicKeyX963: Data
    ) throws -> Data {
        if let value = binding.bindingV5 {
            return try DeviceEnrollmentBindingProtocolV5.encodeRecord(
                value, publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKeyX963),
                signature: DeviceAuthenticationProtocolV2.normalizeP1363Signature(
                    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(signature))
            )
        }
        let body = try encodeBody(binding)
        try verify(
            signature: signature,
            for: bindingSignatureDomain + body,
            with: publicKeyX963
        )
        return body + signature
    }

    private static func encodeBody(_ binding: BrewMDMEnrollmentBinding) throws -> Data {
        var body = magic
        try append(binding.origin, to: &body)
        try append(binding.instanceID, to: &body)
        try append(binding.deviceID, to: &body)
        try append(binding.keyID, to: &body)
        try append(binding.keyFingerprint, to: &body)
        try append(binding.deviceAuthorityVersion, to: &body)
        if let epoch = binding.expectedPolicyKeyEpoch {
            try append(Data([1]), to: &body)
            try append(epoch, to: &body)
        } else {
            try append(Data([0]), to: &body)
        }
        let platformPrefix = try binding.validatedPlatformPrefix()
        try append(platformPrefix.platform, to: &body)
        try append(platformPrefix.homebrewPrefix, to: &body)
        try append(Data([binding.approvalProvenance == .interactive ? 0 : 1]), to: &body)
        return body
    }

    private static func decode(
        _ data: Data,
        verifyingWith publicKeyX963: Data
    ) throws -> BrewMDMEnrollmentBinding {
        guard data.count >= magic.count + signatureBytes else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        let signatureStart = data.count - signatureBytes
        let body = data.prefix(signatureStart)
        try verify(
            signature: Data(data.suffix(signatureBytes)),
            for: bindingSignatureDomain + body,
            with: publicKeyX963
        )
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
        let deviceAuthorityVersion = try takeIntegerField(from: body, index: &index)
        let epochPresence = try takeField(from: body, index: &index)
        let expectedPolicyKeyEpoch: UInt64?
        switch epochPresence {
        case Data([0]):
            expectedPolicyKeyEpoch = nil
        case Data([1]):
            expectedPolicyKeyEpoch = try takeIntegerField(from: body, index: &index)
        default:
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        guard let platform = String(
            data: try takeField(from: body, index: &index),
            encoding: .utf8
        ),
        let homebrewPrefix = String(
            data: try takeField(from: body, index: &index),
            encoding: .utf8
        ) else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        let approvalProvenance: EnrollmentApprovalProvenance
        if index == body.count {
            // Pre-provenance v4 records are ordinary interactive enrollments.
            approvalProvenance = .interactive
        } else {
            switch try takeField(from: body, index: &index) {
            case Data([0]): approvalProvenance = .interactive
            case Data([1]): approvalProvenance = .organisationalAuthorisation
            default: throw BrewMDMEnrollmentBindingError.corrupt
            }
        }
        guard index == body.count else { throw BrewMDMEnrollmentBindingError.corrupt }
        do {
            return try BrewMDMEnrollmentBinding(
                origin: origin,
                instanceID: instanceID,
                deviceID: deviceID,
                keyID: keyID,
                keyFingerprint: fingerprint,
                deviceAuthorityVersion: deviceAuthorityVersion,
                expectedPolicyKeyEpoch: expectedPolicyKeyEpoch,
                platform: platform,
                homebrewPrefix: homebrewPrefix,
                approvalProvenance: approvalProvenance
            )
        } catch {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
    }

    private static func verify(signature: Data, for message: Data, with publicKeyX963: Data) throws {
        guard let publicKey = try? P256.Signing.PublicKey(x963Representation: publicKeyX963),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              publicKey.isValidSignature(signature, for: message)
        else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
    }

    private static func validateLegacyV3Encoding(_ data: Data) throws {
        guard data.count >= legacyV3Magic.count + DeviceAuthenticationV2Limits.digestBytes else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        let digestStart = data.count - DeviceAuthenticationV2Limits.digestBytes
        let body = data.prefix(digestStart)
        guard Data(SHA256.hash(data: body)) == data.suffix(DeviceAuthenticationV2Limits.digestBytes)
        else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        var index = 0
        guard try take(legacyV3Magic.count, from: body, index: &index) == legacyV3Magic else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        _ = try decodeLegacyV3Body(body, index: &index)
    }

    private static func decodeLegacyV3Body(
        _ body: Data.SubSequence,
        index: inout Int
    ) throws -> BrewMDMEnrollmentBinding {
        guard let origin = String(data: try takeField(from: body, index: &index), encoding: .utf8),
              let instanceID = String(data: try takeField(from: body, index: &index), encoding: .utf8),
              let deviceID = String(data: try takeField(from: body, index: &index), encoding: .utf8),
              let keyID = String(data: try takeField(from: body, index: &index), encoding: .utf8)
        else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        let fingerprint = try takeField(from: body, index: &index)
        let deviceAuthorityVersion = try takeIntegerField(from: body, index: &index)
        let epochPresence = try takeField(from: body, index: &index)
        let expectedPolicyKeyEpoch: UInt64?
        switch epochPresence {
        case Data([0]): expectedPolicyKeyEpoch = nil
        case Data([1]): expectedPolicyKeyEpoch = try takeIntegerField(from: body, index: &index)
        default: throw BrewMDMEnrollmentBindingError.corrupt
        }
        guard let platform = String(data: try takeField(from: body, index: &index), encoding: .utf8),
              let homebrewPrefix = String(data: try takeField(from: body, index: &index), encoding: .utf8),
              index == body.count
        else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        do {
            return try BrewMDMEnrollmentBinding(
                origin: origin,
                instanceID: instanceID,
                deviceID: deviceID,
                keyID: keyID,
                keyFingerprint: fingerprint,
                deviceAuthorityVersion: deviceAuthorityVersion,
                expectedPolicyKeyEpoch: expectedPolicyKeyEpoch,
                platform: platform,
                homebrewPrefix: homebrewPrefix
            )
        } catch {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
    }

    private static func validateLegacyV2Encoding(_ data: Data) throws {
        guard data.count >= legacyV2Magic.count + DeviceAuthenticationV2Limits.digestBytes else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        let digestStart = data.count - DeviceAuthenticationV2Limits.digestBytes
        let body = data.prefix(digestStart)
        guard Data(SHA256.hash(data: body))
            == data.suffix(DeviceAuthenticationV2Limits.digestBytes)
        else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        var index = 0
        guard try take(legacyV2Magic.count, from: body, index: &index) == legacyV2Magic else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        guard let origin = String(
            data: try takeField(from: body, index: &index),
            encoding: .utf8
        ),
        let originURL = URL(string: origin),
        originURL.absoluteString == origin,
        (try? EnrollmentOrigin(originURL)) != nil,
        let instanceID = String(
            data: try takeField(from: body, index: &index),
            encoding: .utf8
        ),
        let deviceID = String(
            data: try takeField(from: body, index: &index),
            encoding: .utf8
        ),
        let keyID = String(
            data: try takeField(from: body, index: &index),
            encoding: .utf8
        ),
        Self.isCanonicalUUID(instanceID),
        Self.isCanonicalUUID(deviceID),
        Self.isCanonicalUUID(keyID),
        try takeField(from: body, index: &index).count
            == DeviceAuthenticationV2Limits.digestBytes
        else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        try Self.validatePositiveSafeInteger(
            takeIntegerField(from: body, index: &index)
        )
        switch try takeField(from: body, index: &index) {
        case Data([0]): break
        case Data([1]):
            try Self.validatePositiveSafeInteger(
                takeIntegerField(from: body, index: &index)
            )
        default: throw BrewMDMEnrollmentBindingError.corrupt
        }
        guard index == body.count else { throw BrewMDMEnrollmentBindingError.corrupt }
    }

    private static func isCanonicalUUID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    private static func validatePositiveSafeInteger(_ value: UInt64) throws {
        guard value >= DeviceEnrollmentCommitmentV1Limits.minimumPositiveInteger,
              value <= DeviceEnrollmentCommitmentV1Limits.maximumSafeInteger
        else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
    }

    private static func readBoundedRecord(_ descriptor: Int32) throws -> Data {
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
        return data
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

    private static func append(_ value: UInt64, to data: inout Data) throws {
        var encoded = value.bigEndian
        try withUnsafeBytes(of: &encoded) { bytes in
            try append(Data(bytes), to: &data)
        }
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

    private static func takeIntegerField(
        from data: Data.SubSequence,
        index: inout Int
    ) throws -> UInt64 {
        let encoded = try takeField(from: data, index: &index)
        guard encoded.count == MemoryLayout<UInt64>.size else {
            throw BrewMDMEnrollmentBindingError.corrupt
        }
        return encoded.withUnsafeBytes { pointer in
            pointer.loadUnaligned(as: UInt64.self).bigEndian
        }
    }

    private static func entryExists(_ name: String, directory: Int32) throws -> Bool {
        var status = stat()
        let result = fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW)
        let lookupErrno = errno
        return try interpretEntryLookup(result: result, failureErrno: lookupErrno)
    }

    static func interpretEntryLookup(
        result: Int32,
        failureErrno: Int32
    ) throws -> Bool {
        if result == 0 { return true }
        guard result == -1, failureErrno == ENOENT else {
            throw BrewMDMEnrollmentBindingError.unsafeRecord
        }
        return false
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
