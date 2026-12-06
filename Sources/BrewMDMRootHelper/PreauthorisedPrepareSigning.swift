import BrewMDMLogging
import BrewMDMProtocol
import BrewMDMXPC
import CryptoKit
import Darwin
import Foundation
import Security

package enum BrewMDMPreauthorisedPrepareBindingError: Error, Equatable, Sendable {
    case absent
    case invalid
    case conflict
    case corrupt
    case unsafeRecord
    case persistence
    case unavailable
}

package protocol BrewMDMPreauthorisedPrepareEpochProviding: Sendable {
    func declaredEpochs() throws -> [UInt64]
}

package struct BrewMDMUnavailablePreauthorisedPrepareEpochProvider:
    BrewMDMPreauthorisedPrepareEpochProviding
{
    package init() {}

    package func declaredEpochs() throws -> [UInt64] {
        throw BrewMDMPreauthorisedPrepareBindingError.unavailable
    }
}

package struct BrewMDMPreauthorisedPrepareBinding: Equatable, Sendable {
    package let instanceId: String
    package let authorizationId: String
    package let keyFingerprint: Data
    package let serializerVersion: UInt8
    package let prepareAttemptNonce: Data
    package let endpointUpdateVariant: String
    package let proposedDeviceName: String

    package init(
        instanceId: String,
        authorizationId: String,
        keyFingerprint: Data,
        serializerVersion: UInt8 = 1,
        prepareAttemptNonce: Data,
        endpointUpdateVariant: String,
        proposedDeviceName: String
    ) throws {
        guard UUID(uuidString: instanceId)?.uuidString.lowercased() == instanceId,
              UUID(uuidString: authorizationId)?.uuidString.lowercased() == authorizationId,
              keyFingerprint.count == DeviceAuthenticationV2Limits.digestBytes,
              serializerVersion == 1,
              prepareAttemptNonce.count == DeviceAuthenticationV2Limits.credentialBytes,
              ["test", "production"].contains(endpointUpdateVariant),
              !proposedDeviceName.isEmpty,
              proposedDeviceName.utf8.count <= DeviceAuthenticationV2Limits.deviceNameUtf8Bytes
        else {
            throw BrewMDMPreauthorisedPrepareBindingError.invalid
        }
        self.instanceId = instanceId
        self.authorizationId = authorizationId
        self.keyFingerprint = keyFingerprint
        self.serializerVersion = serializerVersion
        self.prepareAttemptNonce = prepareAttemptNonce
        self.endpointUpdateVariant = endpointUpdateVariant
        self.proposedDeviceName = proposedDeviceName
    }

    package func matches(
        _ request: BrewMDMPreauthorisedPrepareRequest,
        keyFingerprint: Data
    ) -> Bool {
        instanceId == request.instanceId
            && authorizationId == request.authorizationId
            && self.keyFingerprint == keyFingerprint
            && endpointUpdateVariant == request.endpointUpdateVariant
            && proposedDeviceName == request.proposedDeviceName
    }
}

package struct BrewMDMStoredPreauthorisedPrepareBinding: Equatable, Sendable {
    package let binding: BrewMDMPreauthorisedPrepareBinding
    package let signatureP1363: Data
}

package protocol BrewMDMPreauthorisedPrepareBindingStoring: Sendable {
    func loadOrCreate(
        request: BrewMDMPreauthorisedPrepareRequest,
        keyFingerprint: Data,
        publicKeyX963: Data,
        sign: (Data) throws -> Data
    ) throws -> BrewMDMStoredPreauthorisedPrepareBinding
    func recordVerifiedZeroUseTerminal(_ response: Data) throws
    func releaseAfterVerifiedTerminal() throws
}

package struct BrewMDMPreauthorisedPrepareSigner: Sendable {
    private let custody: any BrewMDMRootHelperDeviceIdentityCustody
    private let bindingStore: any BrewMDMPreauthorisedPrepareBindingStoring
    private let epochProvider: any BrewMDMPreauthorisedPrepareEpochProviding
    private let outstandingResponse: BrewMDMPreauthorisedOutstandingResponse?

    package init(
        custody: any BrewMDMRootHelperDeviceIdentityCustody,
        bindingStore: any BrewMDMPreauthorisedPrepareBindingStoring,
        epochProvider: any BrewMDMPreauthorisedPrepareEpochProviding,
        outstandingResponse: BrewMDMPreauthorisedOutstandingResponse? = nil
    ) {
        self.custody = custody
        self.bindingStore = bindingStore
        self.epochProvider = epochProvider
        self.outstandingResponse = outstandingResponse
    }

    package func sign(
        _ request: BrewMDMPreauthorisedPrepareRequest,
        recordPhase: (BrewMDMEndpointLogStage) -> Void = { _ in }
    ) throws -> BrewMDMPreauthorisedPrepareSigningResult {
        recordPhase(.prepareIdentity)
        let identity = try custody.identity()
        let publicKey = identity.publicKeyX963
        guard identity.custodyIdentifier
                == BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
              publicKey.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil
        else {
            throw BrewMDMPreauthorisedPrepareBindingError.unavailable
        }
        recordPhase(.prepareResponseTrust)
        let epochs = try epochProvider.declaredEpochs()
        try Self.validateEpochs(epochs)
        let fingerprint = Data(SHA256.hash(data: publicKey))
        recordPhase(.prepareBinding)
        let stored = try bindingStore.loadOrCreate(
            request: request,
            keyFingerprint: fingerprint,
            publicKeyX963: publicKey
        ) { message in
            recordPhase(.prepareBindingSign)
            let value = try custody.sign(message: message, purpose: .deviceAuthenticationV2)
            guard value.publicKeyX963 == publicKey else {
                throw BrewMDMPreauthorisedPrepareBindingError.conflict
            }
            // A failure after the signing callback returns belongs to the store.
            recordPhase(.prepareBinding)
            return value.signatureP1363
        }
        guard stored.binding.matches(request, keyFingerprint: fingerprint) else {
            throw BrewMDMPreauthorisedPrepareBindingError.conflict
        }

        recordPhase(.prepareFrames)
        let reconcile = request.mode == .reconcile
        var value: [String: Any] = [
            "messageType": reconcile
                ? "preauthorized-reconciliation-request"
                : "preauthorized-prepare-initiation",
            "protocolVersion": 2,
            "serializerVersion": 1,
            "instanceId": request.instanceId,
            "authorizationId": request.authorizationId,
            "keyFingerprint": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(fingerprint),
            "prepareAttemptNonce": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                stored.binding.prepareAttemptNonce
            ),
            "requestNonce": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                request.requestNonce
            ),
            "endpointUpdateVariant": request.endpointUpdateVariant,
            "proposedDeviceName": request.proposedDeviceName,
            "publicKey": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKey),
            "trustedResponseSigningEpochs": epochs.map(NSNumber.init(value:)),
            // The signature is not a frame, but the protocol's builder validates
            // its shape. Reuse the helper-created binding signature as a valid
            // placeholder before signing the returned frame bytes themselves.
            "signature": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                try Self.normalizedSignature(stored.signatureP1363)
            ),
        ]
        if !reconcile {
            value["prepareMode"] = request.mode.rawValue
        }
        if let capability = request.capability {
            value["preAuthorization"] =
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(capability)
        }
        let frames = try PreauthorisedEnrollmentProtocolV2.buildRequestSignedBytes(value)
        recordPhase(.prepareFrameSign)
        let signed = try custody.sign(message: frames, purpose: .deviceAuthenticationV2)
        guard signed.publicKeyX963 == publicKey else {
            throw BrewMDMPreauthorisedPrepareBindingError.conflict
        }
        let result = BrewMDMPreauthorisedPrepareSigningResult(
            custodyIdentifier: identity.custodyIdentifier,
            publicKeyX963: publicKey,
            signedFrames: frames,
            signatureP1363: try Self.normalizedSignature(signed.signatureP1363),
            declaredEpochs: epochs,
            prepareAttemptNonce: stored.binding.prepareAttemptNonce
        )
        outstandingResponse?.replace(try BrewMDMPreauthorisedResponseExpectation(
            request: request,
            publicKeyX963: publicKey,
            prepareAttemptNonce: stored.binding.prepareAttemptNonce,
            declaredEpochs: epochs
        ))
        return result
    }

    private static func normalizedSignature(_ signature: Data) throws -> Data {
        let encoded = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(signature)
        let normalized = try DeviceAuthenticationProtocolV2.normalizeP1363Signature(encoded)
        return try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            normalized,
            expectedByteCount: DeviceAuthenticationV2Limits.signatureBytes
        )
    }

    private static func validateEpochs(_ epochs: [UInt64]) throws {
        guard !epochs.isEmpty,
              epochs.allSatisfy({
                $0 >= PreauthorisedEnrollmentProtocolV2.minimumEpoch
                    && $0 <= PreauthorisedEnrollmentProtocolV2.maximumEpoch
              }),
              zip(epochs, epochs.dropFirst()).allSatisfy({ $0.0 > $0.1 })
        else {
            throw BrewMDMPreauthorisedPrepareBindingError.unavailable
        }
    }
}

package final class DarwinBrewMDMPreauthorisedPrepareBindingStore:
    BrewMDMPreauthorisedPrepareBindingStoring, @unchecked Sendable
{
    private static let bindingName = BrewMDMPreauthorisedCustodyLayout.prepareBindingName
    private static let zeroUseTerminalName = BrewMDMPreauthorisedCustodyLayout.zeroUseTerminalName
    private static let lockName = BrewMDMPreauthorisedCustodyLayout.prepareLockName
    private static let magic = Data([0x42, 0x4d, 0x50, 0x42])
    private static let version: UInt8 = 1
    private static let signatureDomain =
        Data("brewmdm/preauthorised-prepare-binding/v1".utf8) + Data([0])

    private let directory: String
    private let directoryOwner: uid_t
    private let directoryGroup: gid_t
    private let directoryMode: mode_t
    private let fileOwner: uid_t
    private let fileGroup: gid_t
    package init(serviceAccountGroup: gid_t) {
        directory = BrewMDMPreauthorisedCustodyLayout.directory
        directoryOwner = 0
        directoryGroup = serviceAccountGroup
        directoryMode = BrewMDMPreauthorisedCustodyLayout.mode
        fileOwner = 0
        fileGroup = 0
    }

    package init(
        testDirectory: String,
        directoryOwner: uid_t,
        directoryGroup: gid_t,
        directoryMode: mode_t,
        fileOwner: uid_t,
        fileGroup: gid_t
    ) {
        directory = testDirectory
        self.directoryOwner = directoryOwner
        self.directoryGroup = directoryGroup
        self.directoryMode = directoryMode
        self.fileOwner = fileOwner
        self.fileGroup = fileGroup
    }

    package func loadOrCreate(
        request: BrewMDMPreauthorisedPrepareRequest,
        keyFingerprint: Data,
        publicKeyX963: Data,
        sign: (Data) throws -> Data
    ) throws -> BrewMDMStoredPreauthorisedPrepareBinding {
        try withExclusiveLock {
            do {
                let stored = try read(verifyingWith: publicKeyX963)
                guard stored.binding.matches(request, keyFingerprint: keyFingerprint) else {
                    throw BrewMDMPreauthorisedPrepareBindingError.conflict
                }
                return stored
            } catch BrewMDMPreauthorisedPrepareBindingError.absent {
                guard request.mode == .first else {
                    throw BrewMDMPreauthorisedPrepareBindingError.absent
                }
                try removeZeroUseTerminalIfPresent()
                let binding = try BrewMDMPreauthorisedPrepareBinding(
                    instanceId: request.instanceId,
                    authorizationId: request.authorizationId,
                    keyFingerprint: keyFingerprint,
                    prepareAttemptNonce: try Self.randomNonce(),
                    endpointUpdateVariant: request.endpointUpdateVariant,
                    proposedDeviceName: request.proposedDeviceName
                )
                let body = try Self.encodeBody(binding)
                let signature = try sign(Self.signatureDomain + body)
                guard signature.count == DeviceAuthenticationV2Limits.signatureBytes else {
                    throw BrewMDMPreauthorisedPrepareBindingError.persistence
                }
                let stored = BrewMDMStoredPreauthorisedPrepareBinding(
                    binding: binding,
                    signatureP1363: signature
                )
                try persist(stored)
                guard try read(verifyingWith: publicKeyX963) == stored else {
                    throw BrewMDMPreauthorisedPrepareBindingError.persistence
                }
                return stored
            }
        }
    }

    package func recordVerifiedZeroUseTerminal(_ response: Data) throws {
        let value = try PreauthorisedEnrollmentProtocolV2.decodeTransport(response)
        guard ["revoked", "terminal-without-binding"].contains(
            value["disposition"] as? String
        ) else {
            throw BrewMDMPreauthorisedPrepareBindingError.conflict
        }
        try withExclusiveLock {
            if let existing = try readRawIfPresent(named: Self.zeroUseTerminalName) {
                guard existing == response else {
                    throw BrewMDMPreauthorisedPrepareBindingError.conflict
                }
                return
            }
            try persistRaw(response, named: Self.zeroUseTerminalName)
        }
    }

    package func releaseAfterVerifiedTerminal() throws {
        try withExclusiveLock {
            guard let terminal = try readRawIfPresent(named: Self.zeroUseTerminalName),
                  let value = try? PreauthorisedEnrollmentProtocolV2.decodeTransport(terminal),
                  ["revoked", "terminal-without-binding"].contains(
                    value["disposition"] as? String
                  )
            else {
                throw BrewMDMPreauthorisedPrepareBindingError.conflict
            }
            try withDirectory { parent in
                let layoutNames = [
                    BrewMDMPreauthorisedCustodyLayout.capabilityName,
                    BrewMDMPreauthorisedCustodyLayout.transitionName,
                ]
                guard layoutNames.allSatisfy({ Self.entryIsAbsent(parent, $0) }) else {
                    throw BrewMDMPreauthorisedPrepareBindingError.conflict
                }
                guard unlinkat(parent, Self.bindingName, 0) == 0 || errno == ENOENT,
                      fsync(parent) == 0
                else {
                    throw BrewMDMPreauthorisedPrepareBindingError.persistence
                }
            }
        }
    }

    private func removeZeroUseTerminalIfPresent() throws {
        try withDirectory { parent in
            guard unlinkat(parent, Self.zeroUseTerminalName, 0) == 0 || errno == ENOENT,
                  fsync(parent) == 0
            else {
                throw BrewMDMPreauthorisedPrepareBindingError.persistence
            }
        }
    }

    private func readRawIfPresent(named name: String) throws -> Data? {
        try withDirectory { parent in
            let descriptor = openat(
                parent,
                name,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT { return nil }
                throw BrewMDMPreauthorisedPrepareBindingError.unsafeRecord
            }
            defer { _ = close(descriptor) }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == fileOwner,
                  status.st_gid == fileGroup,
                  (status.st_mode & 0o7777) == 0o600,
                  status.st_nlink == 1,
                  status.st_size > 0,
                  status.st_size <= DeviceAuthenticationV2Limits.enrollmentIngressBytes
            else {
                throw BrewMDMPreauthorisedPrepareBindingError.unsafeRecord
            }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count == 0 { return data }
                if count < 0, errno == EINTR { continue }
                guard count > 0,
                      data.count <= DeviceAuthenticationV2Limits.enrollmentIngressBytes - count
                else { throw BrewMDMPreauthorisedPrepareBindingError.corrupt }
                data.append(buffer, count: count)
            }
        }
    }

    private func persistRaw(_ data: Data, named name: String) throws {
        try withDirectory { parent in
            let temporaryName = ".\(name).tmp.\(UUID().uuidString)"
            let descriptor = openat(
                parent,
                temporaryName,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                0o600
            )
            guard descriptor >= 0 else {
                throw BrewMDMPreauthorisedPrepareBindingError.persistence
            }
            var renamed = false
            defer {
                _ = close(descriptor)
                if !renamed { _ = unlinkat(parent, temporaryName, 0) }
            }
            guard fchown(descriptor, fileOwner, fileGroup) == 0,
                  fchmod(descriptor, 0o600) == 0,
                  writeAll(data, to: descriptor),
                  fsync(descriptor) == 0,
                  renameat(parent, temporaryName, parent, name) == 0,
                  fsync(parent) == 0
            else { throw BrewMDMPreauthorisedPrepareBindingError.persistence }
            renamed = true
        }
    }

    private static func entryIsAbsent(_ parent: Int32, _ name: String) -> Bool {
        var status = stat()
        return fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
    }

    private func read(
        verifyingWith publicKeyX963: Data
    ) throws -> BrewMDMStoredPreauthorisedPrepareBinding {
        try withDirectory { parent in
            let descriptor = openat(
                parent,
                Self.bindingName,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT { throw BrewMDMPreauthorisedPrepareBindingError.absent }
                throw BrewMDMPreauthorisedPrepareBindingError.unsafeRecord
            }
            defer { _ = close(descriptor) }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == fileOwner,
                  status.st_gid == fileGroup,
                  (status.st_mode & 0o7777) == 0o600,
                  status.st_nlink == 1,
                  status.st_size > 0,
                  status.st_size <= DeviceAuthenticationV2Limits.authenticationIngressBytes
            else {
                throw BrewMDMPreauthorisedPrepareBindingError.unsafeRecord
            }
            var data = Data()
            var buffer = [UInt8](
                repeating: 0,
                count: DeviceAuthenticationV2Limits.authenticationIngressBytes
            )
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                guard count >= 0 else {
                    throw BrewMDMPreauthorisedPrepareBindingError.persistence
                }
                if count == 0 { break }
                guard data.count <= DeviceAuthenticationV2Limits.authenticationIngressBytes - count
                else {
                    throw BrewMDMPreauthorisedPrepareBindingError.corrupt
                }
                data.append(buffer, count: count)
            }
            return try Self.decode(data, verifyingWith: publicKeyX963)
        }
    }

    private func persist(_ stored: BrewMDMStoredPreauthorisedPrepareBinding) throws {
        let data = try Self.encode(stored)
        try withDirectory { parent in
            let temporaryName = ".preauthorised-prepare-binding.v1.tmp.\(UUID().uuidString)"
            let descriptor = openat(
                parent,
                temporaryName,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                0o600
            )
            guard descriptor >= 0 else {
                throw BrewMDMPreauthorisedPrepareBindingError.persistence
            }
            var renamed = false
            defer {
                _ = close(descriptor)
                if !renamed { _ = unlinkat(parent, temporaryName, 0) }
            }
            guard fchown(descriptor, fileOwner, fileGroup) == 0,
                  fchmod(descriptor, 0o600) == 0,
                  writeAll(data, to: descriptor),
                  fsync(descriptor) == 0,
                  renameatx_np(
                    parent,
                    temporaryName,
                    parent,
                    Self.bindingName,
                    UInt32(RENAME_EXCL)
                  ) == 0,
                  fsync(parent) == 0
            else {
                throw BrewMDMPreauthorisedPrepareBindingError.persistence
            }
            renamed = true
        }
    }

    private func withExclusiveLock<Result>(_ body: () throws -> Result) throws -> Result {
        try withDirectory { parent in
            var descriptor = openat(
                parent,
                Self.lockName,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                0o600
            )
            let created = descriptor >= 0
            if !created {
                guard errno == EEXIST else {
                    throw BrewMDMPreauthorisedPrepareBindingError.persistence
                }
                descriptor = openat(
                    parent,
                    Self.lockName,
                    O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
                )
            }
            guard descriptor >= 0 else {
                throw BrewMDMPreauthorisedPrepareBindingError.persistence
            }
            defer { _ = close(descriptor) }
            // Only a lock created by this call is re-owned; a pre-existing inode
            // is checked and never changed.
            if created {
                guard fchown(descriptor, fileOwner, fileGroup) == 0,
                      fchmod(descriptor, 0o600) == 0
                else {
                    throw BrewMDMPreauthorisedPrepareBindingError.persistence
                }
            }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == fileOwner,
                  status.st_gid == fileGroup,
                  (status.st_mode & 0o7777) == 0o600,
                  status.st_nlink == 1,
                  flock(descriptor, LOCK_EX) == 0
            else {
                throw BrewMDMPreauthorisedPrepareBindingError.persistence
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
        guard descriptor >= 0 else {
            throw BrewMDMPreauthorisedPrepareBindingError.unsafeRecord
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == directoryOwner,
              status.st_gid == directoryGroup,
              (status.st_mode & 0o7777) == directoryMode
        else {
            throw BrewMDMPreauthorisedPrepareBindingError.unsafeRecord
        }
        return try body(descriptor)
    }

    private static func encode(
        _ stored: BrewMDMStoredPreauthorisedPrepareBinding
    ) throws -> Data {
        let body = try encodeBody(stored.binding)
        var result = magic
        result.append(version)
        result.append(uint32(UInt32(body.count)))
        result.append(body)
        result.append(stored.signatureP1363)
        return result
    }

    private static func decode(
        _ data: Data,
        verifyingWith publicKeyX963: Data
    ) throws -> BrewMDMStoredPreauthorisedPrepareBinding {
        guard data.count >= magic.count + 1 + 4 + DeviceAuthenticationV2Limits.signatureBytes,
              data.prefix(magic.count) == magic,
              data[magic.count] == version
        else {
            throw BrewMDMPreauthorisedPrepareBindingError.corrupt
        }
        let lengthOffset = magic.count + 1
        let bodyLength = Int(readUInt32(data[lengthOffset..<(lengthOffset + 4)]))
        let bodyStart = lengthOffset + 4
        let bodyEnd = bodyStart + bodyLength
        guard bodyEnd + DeviceAuthenticationV2Limits.signatureBytes == data.count else {
            throw BrewMDMPreauthorisedPrepareBindingError.corrupt
        }
        let body = Data(data[bodyStart..<bodyEnd])
        let signature = Data(data[bodyEnd...])
        guard let key = try? P256.Signing.PublicKey(x963Representation: publicKeyX963),
              let value = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              key.isValidSignature(value, for: signatureDomain + body)
        else {
            throw BrewMDMPreauthorisedPrepareBindingError.corrupt
        }
        let binding = try decodeBody(body)
        guard binding.keyFingerprint == Data(SHA256.hash(data: publicKeyX963)) else {
            throw BrewMDMPreauthorisedPrepareBindingError.conflict
        }
        return BrewMDMStoredPreauthorisedPrepareBinding(
            binding: binding,
            signatureP1363: signature
        )
    }

    private static func encodeBody(_ binding: BrewMDMPreauthorisedPrepareBinding) throws -> Data {
        try frame([
            Data(binding.instanceId.utf8),
            Data(binding.authorizationId.utf8),
            binding.keyFingerprint,
            Data([binding.serializerVersion]),
            binding.prepareAttemptNonce,
            Data(binding.endpointUpdateVariant.utf8),
            Data(binding.proposedDeviceName.utf8),
        ])
    }

    private static func decodeBody(_ body: Data) throws -> BrewMDMPreauthorisedPrepareBinding {
        let values = try parseFrames(body, count: 7)
        guard let instanceId = String(data: values[0], encoding: .utf8),
              let authorizationId = String(data: values[1], encoding: .utf8),
              values[3].count == 1,
              let variant = String(data: values[5], encoding: .utf8),
              let deviceName = String(data: values[6], encoding: .utf8)
        else {
            throw BrewMDMPreauthorisedPrepareBindingError.corrupt
        }
        return try BrewMDMPreauthorisedPrepareBinding(
            instanceId: instanceId,
            authorizationId: authorizationId,
            keyFingerprint: values[2],
            serializerVersion: values[3][0],
            prepareAttemptNonce: values[4],
            endpointUpdateVariant: variant,
            proposedDeviceName: deviceName
        )
    }

    private static func frame(_ values: [Data]) throws -> Data {
        var result = Data()
        for value in values {
            guard value.count <= Int(UInt16.max) else {
                throw BrewMDMPreauthorisedPrepareBindingError.invalid
            }
            result.append(UInt8((value.count >> 8) & 0xff))
            result.append(UInt8(value.count & 0xff))
            result.append(value)
        }
        return result
    }

    private static func parseFrames(_ data: Data, count: Int) throws -> [Data] {
        var offset = 0
        var values: [Data] = []
        for _ in 0..<count {
            guard offset + 2 <= data.count else {
                throw BrewMDMPreauthorisedPrepareBindingError.corrupt
            }
            let length = (Int(data[offset]) << 8) | Int(data[offset + 1])
            offset += 2
            guard offset + length <= data.count else {
                throw BrewMDMPreauthorisedPrepareBindingError.corrupt
            }
            values.append(Data(data[offset..<(offset + length)]))
            offset += length
        }
        guard offset == data.count else {
            throw BrewMDMPreauthorisedPrepareBindingError.corrupt
        }
        return values
    }

    private static func randomNonce() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: DeviceAuthenticationV2Limits.credentialBytes)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw BrewMDMPreauthorisedPrepareBindingError.persistence
        }
        return Data(bytes)
    }

    private static func uint32(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ])
    }

    private static func readUInt32(_ bytes: Data.SubSequence) -> UInt32 {
        bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { pointer in
            var written = 0
            while written < data.count {
                let count = Darwin.write(
                    descriptor,
                    pointer.baseAddress!.advanced(by: written),
                    data.count - written
                )
                guard count > 0 else { return false }
                written += count
            }
            return true
        }
    }
}
