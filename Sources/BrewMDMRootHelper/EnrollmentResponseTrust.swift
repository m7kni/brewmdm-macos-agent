import BrewMDMProtocol
import BrewMDMXPC
import CryptoKit
import Darwin
import Foundation

package enum BrewMDMEnrollmentResponseTrustError: Error, Equatable, Sendable {
    case unavailable
    case conflict
    case corrupt
    case unsafeRecord
    case persistence
    case invalidResponse
    case unknownEpoch
}

package struct BrewMDMEnrollmentResponseTrustPin: Equatable, Sendable {
    package let epoch: UInt64
    package let eligibility: String
    package let publicKey: String

    package init(epoch: UInt64, eligibility: String, publicKey: String) throws {
        guard epoch >= PreauthorisedEnrollmentProtocolV2.minimumEpoch,
              epoch <= PreauthorisedEnrollmentProtocolV2.maximumEpoch,
              ["production", "test-only"].contains(eligibility),
              let decoded = try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                publicKey,
                expectedByteCount: DeviceAuthenticationV2Limits.publicKeyBytes
              ),
              (try? P256.Signing.PublicKey(x963Representation: decoded)) != nil
        else {
            throw BrewMDMEnrollmentResponseTrustError.corrupt
        }
        self.epoch = epoch
        self.eligibility = eligibility
        self.publicKey = publicKey
    }
}

package struct BrewMDMEnrollmentResponseTrustSnapshot: Equatable, Sendable {
    package let declaredEpochs: [UInt64]
    package let pinsByEpoch: [UInt64: String]
}

package protocol BrewMDMEnrollmentResponseTrustProviding:
    BrewMDMPreauthorisedPrepareEpochProviding
{
    func trustSnapshot() throws -> BrewMDMEnrollmentResponseTrustSnapshot
}

package enum BrewMDMEnrollmentResponseTrustPersistenceFaultPoint:
    String, CaseIterable, Sendable
{
    case beforeRecordFsync
    case afterRecordFsync
}

package struct DarwinBrewMDMEnrollmentResponseTrustStoreSystemCalls: @unchecked Sendable {
    private let fsyncImpl: @Sendable (Int32) -> Int32
    private let shouldInterruptImpl: @Sendable (
        BrewMDMEnrollmentResponseTrustPersistenceFaultPoint
    ) -> Bool

    package static let live = Self(
        fsync: { Darwin.fsync($0) },
        shouldInterrupt: { _ in false }
    )

    package init(
        fsync: @escaping @Sendable (Int32) -> Int32,
        shouldInterrupt: @escaping @Sendable (
            BrewMDMEnrollmentResponseTrustPersistenceFaultPoint
        ) -> Bool
    ) {
        fsyncImpl = fsync
        shouldInterruptImpl = shouldInterrupt
    }

    fileprivate func fsync(_ descriptor: Int32) -> Int32 {
        fsyncImpl(descriptor)
    }

    fileprivate func shouldInterrupt(
        at point: BrewMDMEnrollmentResponseTrustPersistenceFaultPoint
    ) -> Bool {
        shouldInterruptImpl(point)
    }
}

package final class DarwinBrewMDMEnrollmentResponseTrustStore:
    BrewMDMEnrollmentResponseTrustProviding, @unchecked Sendable
{
    private static let recordName = BrewMDMPreauthorisedCustodyLayout.responseTrustName
    private static let lockName = BrewMDMPreauthorisedCustodyLayout.responseTrustLockName
    private static let magic = Data("BMDMERT1".utf8)
    private static let digestBytes = 32
    private static let recordBytes = 8 + 1 + DeviceAuthenticationV2Limits.publicKeyBytes
    private static let maximumBytes = DeviceAuthenticationV2Limits.enrollmentIngressBytes
    private static let processLock = NSLock()

    private let packageRoots: [EnrollmentResponseSigningRootV1]
    private let eligibility: String
    private let directory: String
    private let directoryOwner: uid_t
    private let directoryGroup: gid_t
    private let directoryMode: mode_t
    private let fileOwner: uid_t
    private let fileGroup: gid_t
    private let systemCalls: DarwinBrewMDMEnrollmentResponseTrustStoreSystemCalls

    package init(
        packageRoots: [EnrollmentResponseSigningRootV1],
        eligibility: String,
        serviceAccountGroup: gid_t
    ) {
        self.packageRoots = packageRoots
        self.eligibility = eligibility
        directory = BrewMDMPreauthorisedCustodyLayout.directory
        directoryOwner = 0
        directoryGroup = serviceAccountGroup
        directoryMode = BrewMDMPreauthorisedCustodyLayout.mode
        fileOwner = 0
        fileGroup = 0
        systemCalls = .live
    }

    package init(
        packageRoots: [EnrollmentResponseSigningRootV1],
        eligibility: String,
        testDirectory: String,
        directoryOwner: uid_t,
        directoryGroup: gid_t,
        directoryMode: mode_t,
        fileOwner: uid_t,
        fileGroup: gid_t,
        systemCalls: DarwinBrewMDMEnrollmentResponseTrustStoreSystemCalls = .live
    ) {
        self.packageRoots = packageRoots
        self.eligibility = eligibility
        directory = testDirectory
        self.directoryOwner = directoryOwner
        self.directoryGroup = directoryGroup
        self.directoryMode = directoryMode
        self.fileOwner = fileOwner
        self.fileGroup = fileGroup
        self.systemCalls = systemCalls
    }

    package func declaredEpochs() throws -> [UInt64] {
        try trustSnapshot().declaredEpochs
    }

    package func trustSnapshot() throws -> BrewMDMEnrollmentResponseTrustSnapshot {
        try Self.processLock.withLock {
            try withExclusiveFileLock {
                let stored = try readRecord()
                var merged = stored ?? []
                for generated in packageRoots where generated.eligibility == eligibility {
                    let pin = try BrewMDMEnrollmentResponseTrustPin(
                        epoch: generated.epoch,
                        eligibility: generated.eligibility,
                        publicKey: generated.publicKey
                    )
                    if let existing = merged.first(where: { $0.epoch == pin.epoch }) {
                        guard existing == pin else {
                            throw BrewMDMEnrollmentResponseTrustError.conflict
                        }
                    } else {
                        merged.append(pin)
                    }
                }
                try Self.validateUniquePins(merged)
                merged.sort { $0.epoch > $1.epoch }
                if stored != merged, !merged.isEmpty {
                    try persist(merged)
                }
                let eligible = merged.filter { $0.eligibility == eligibility }
                guard !eligible.isEmpty else {
                    throw BrewMDMEnrollmentResponseTrustError.unavailable
                }
                return BrewMDMEnrollmentResponseTrustSnapshot(
                    declaredEpochs: eligible.map(\.epoch),
                    pinsByEpoch: Dictionary(uniqueKeysWithValues: eligible.map {
                        ($0.epoch, $0.publicKey)
                    })
                )
            }
        }
    }

    private func readRecord() throws -> [BrewMDMEnrollmentResponseTrustPin]? {
        try withDirectory { parent in
            let descriptor = openat(
                parent,
                Self.recordName,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT { return nil }
                throw BrewMDMEnrollmentResponseTrustError.unsafeRecord
            }
            defer { _ = close(descriptor) }
            return try readRecord(from: descriptor)
        }
    }

    private func readRecord(
        from descriptor: Int32
    ) throws -> [BrewMDMEnrollmentResponseTrustPin] {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == fileOwner,
              status.st_gid == fileGroup,
              (status.st_mode & 0o7777) == 0o600,
              status.st_nlink == 1,
              status.st_size > 0,
              status.st_size <= Self.maximumBytes
        else {
            throw BrewMDMEnrollmentResponseTrustError.unsafeRecord
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: Self.maximumBytes)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                guard data.count <= Self.maximumBytes - count else {
                    throw BrewMDMEnrollmentResponseTrustError.corrupt
                }
                data.append(buffer, count: count)
                continue
            }
            if count == 0 { break }
            if errno == EINTR { continue }
            throw BrewMDMEnrollmentResponseTrustError.persistence
        }
        return try Self.decode(data)
    }

    private func persist(_ pins: [BrewMDMEnrollmentResponseTrustPin]) throws {
        let data = try Self.encode(pins)
        try withDirectory { parent in
            let temporaryName = ".enrollment-response-trust.v1.tmp.\(UUID().uuidString)"
            let descriptor = openat(
                parent,
                temporaryName,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                0o600
            )
            guard descriptor >= 0 else {
                throw BrewMDMEnrollmentResponseTrustError.persistence
            }
            var published = false
            defer {
                _ = close(descriptor)
                if !published { _ = unlinkat(parent, temporaryName, 0) }
            }
            guard fchown(descriptor, fileOwner, fileGroup) == 0,
                  fchmod(descriptor, 0o600) == 0,
                  Self.writeAll(data, to: descriptor),
                  !systemCalls.shouldInterrupt(at: .beforeRecordFsync),
                  systemCalls.fsync(descriptor) == 0,
                  !systemCalls.shouldInterrupt(at: .afterRecordFsync),
                  lseek(descriptor, 0, SEEK_SET) == 0,
                  try readRecord(from: descriptor) == pins,
                  renameat(parent, temporaryName, parent, Self.recordName) == 0
            else {
                throw BrewMDMEnrollmentResponseTrustError.persistence
            }
            published = true
            // The renamed record is not eligible for declaration until the
            // containing directory has also reached durable storage.
            guard systemCalls.fsync(parent) == 0 else {
                throw BrewMDMEnrollmentResponseTrustError.persistence
            }
        }
    }

    private func withExclusiveFileLock<Result>(_ body: () throws -> Result) throws -> Result {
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
                    throw BrewMDMEnrollmentResponseTrustError.persistence
                }
                descriptor = openat(
                    parent,
                    Self.lockName,
                    O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
                )
            }
            guard descriptor >= 0 else {
                throw BrewMDMEnrollmentResponseTrustError.persistence
            }
            defer { _ = close(descriptor) }
            if created {
                guard fchown(descriptor, fileOwner, fileGroup) == 0,
                      fchmod(descriptor, 0o600) == 0
                else {
                    throw BrewMDMEnrollmentResponseTrustError.persistence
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
                throw BrewMDMEnrollmentResponseTrustError.persistence
            }
            defer { _ = flock(descriptor, LOCK_UN) }
            return try body()
        }
    }

    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else {
            throw BrewMDMEnrollmentResponseTrustError.unsafeRecord
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == directoryOwner,
              status.st_gid == directoryGroup,
              (status.st_mode & 0o7777) == directoryMode
        else {
            throw BrewMDMEnrollmentResponseTrustError.unsafeRecord
        }
        return try body(descriptor)
    }

    private static func encode(_ pins: [BrewMDMEnrollmentResponseTrustPin]) throws -> Data {
        try validateUniquePins(pins)
        guard let count = UInt16(exactly: pins.count) else {
            throw BrewMDMEnrollmentResponseTrustError.persistence
        }
        var body = magic
        body.append(UInt8((count >> 8) & 0xff))
        body.append(UInt8(count & 0xff))
        for pin in pins.sorted(by: { $0.epoch > $1.epoch }) {
            body.append(uint64(pin.epoch))
            body.append(pin.eligibility == "production" ? 0 : 1)
            body.append(try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                pin.publicKey,
                expectedByteCount: DeviceAuthenticationV2Limits.publicKeyBytes
            ))
        }
        guard body.count + digestBytes <= maximumBytes else {
            throw BrewMDMEnrollmentResponseTrustError.persistence
        }
        return body + Data(SHA256.hash(data: body))
    }

    private static func decode(_ data: Data) throws -> [BrewMDMEnrollmentResponseTrustPin] {
        let headerBytes = magic.count + 2
        guard data.count >= headerBytes + digestBytes,
              data.prefix(magic.count) == magic
        else {
            throw BrewMDMEnrollmentResponseTrustError.corrupt
        }
        let digestOffset = data.count - digestBytes
        let body = Data(data[..<digestOffset])
        guard Data(SHA256.hash(data: body)) == data[digestOffset...] else {
            throw BrewMDMEnrollmentResponseTrustError.corrupt
        }
        let countOffset = magic.count
        let count = (Int(data[countOffset]) << 8) | Int(data[countOffset + 1])
        guard digestOffset == headerBytes + count * recordBytes else {
            throw BrewMDMEnrollmentResponseTrustError.corrupt
        }
        var result: [BrewMDMEnrollmentResponseTrustPin] = []
        var offset = headerBytes
        for _ in 0..<count {
            let epoch = readUInt64(data[offset..<(offset + 8)])
            offset += 8
            let eligibility: String
            switch data[offset] {
            case 0: eligibility = "production"
            case 1: eligibility = "test-only"
            default: throw BrewMDMEnrollmentResponseTrustError.corrupt
            }
            offset += 1
            let key = Data(data[offset..<(offset + DeviceAuthenticationV2Limits.publicKeyBytes)])
            offset += DeviceAuthenticationV2Limits.publicKeyBytes
            result.append(try BrewMDMEnrollmentResponseTrustPin(
                epoch: epoch,
                eligibility: eligibility,
                publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(key)
            ))
        }
        try validateUniquePins(result)
        guard result == result.sorted(by: { $0.epoch > $1.epoch }) else {
            throw BrewMDMEnrollmentResponseTrustError.corrupt
        }
        return result
    }

    private static func validateUniquePins(
        _ pins: [BrewMDMEnrollmentResponseTrustPin]
    ) throws {
        guard Set(pins.map(\.epoch)).count == pins.count,
              Set(pins.map(\.publicKey)).count == pins.count
        else {
            throw BrewMDMEnrollmentResponseTrustError.conflict
        }
    }

    private static func uint64(_ value: UInt64) -> Data {
        Data((0..<8).map { offset in
            UInt8((value >> UInt64((7 - offset) * 8)) & 0xff)
        })
    }

    private static func readUInt64(_ bytes: Data.SubSequence) -> UInt64 {
        bytes.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { pointer in
            var offset = 0
            while offset < data.count {
                let count = Darwin.write(
                    descriptor,
                    pointer.baseAddress!.advanced(by: offset),
                    data.count - offset
                )
                if count > 0 {
                    offset += count
                    continue
                }
                if count < 0, errno == EINTR { continue }
                return false
            }
            return true
        }
    }
}

package struct BrewMDMPreauthorisedResponseExpectation: Sendable {
    package let mode: BrewMDMPreauthorisedPrepareMode
    package let instanceId: String
    package let authorizationId: String
    package let endpointUpdateVariant: String
    package let proposedDeviceName: String
    package let requestNonce: Data
    package let publicKeyX963: Data
    package let prepareAttemptNonce: Data
    package let declaredEpochs: [UInt64]

    package init(
        request: BrewMDMPreauthorisedPrepareRequest,
        publicKeyX963: Data,
        prepareAttemptNonce: Data,
        declaredEpochs: [UInt64]
    ) throws {
        guard publicKeyX963.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              (try? P256.Signing.PublicKey(x963Representation: publicKeyX963)) != nil,
              prepareAttemptNonce.count == DeviceAuthenticationV2Limits.credentialBytes,
              !declaredEpochs.isEmpty,
              declaredEpochs.allSatisfy({
                $0 >= PreauthorisedEnrollmentProtocolV2.minimumEpoch
                    && $0 <= PreauthorisedEnrollmentProtocolV2.maximumEpoch
              }),
              zip(declaredEpochs, declaredEpochs.dropFirst()).allSatisfy({ $0.0 > $0.1 })
        else {
            throw BrewMDMEnrollmentResponseTrustError.invalidResponse
        }
        mode = request.mode
        instanceId = request.instanceId
        authorizationId = request.authorizationId
        endpointUpdateVariant = request.endpointUpdateVariant
        proposedDeviceName = request.proposedDeviceName
        requestNonce = request.requestNonce
        self.publicKeyX963 = publicKeyX963
        self.prepareAttemptNonce = prepareAttemptNonce
        self.declaredEpochs = declaredEpochs
    }
}

package final class BrewMDMPreauthorisedOutstandingResponse:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var expectation: BrewMDMPreauthorisedResponseExpectation?

    package init() {}

    package func replace(_ value: BrewMDMPreauthorisedResponseExpectation) {
        lock.withLock { expectation = value }
    }

    package func matching(
        requestNonce: Data
    ) -> BrewMDMPreauthorisedResponseExpectation? {
        lock.withLock {
            guard expectation?.requestNonce == requestNonce else { return nil }
            return expectation
        }
    }
}

package struct BrewMDMPreauthorisedResponseVerifier: Sendable {
    private let trust: any BrewMDMEnrollmentResponseTrustProviding
    private let outstanding: BrewMDMPreauthorisedOutstandingResponse?
    private let bindingStore: (any BrewMDMPreauthorisedPrepareBindingStoring)?

    package init(
        trust: any BrewMDMEnrollmentResponseTrustProviding,
        outstanding: BrewMDMPreauthorisedOutstandingResponse? = nil,
        bindingStore: (any BrewMDMPreauthorisedPrepareBindingStoring)? = nil
    ) {
        self.trust = trust
        self.outstanding = outstanding
        self.bindingStore = bindingStore
    }

    package func verify(_ response: Data) throws -> [String: Any] {
        let value = try decode(response)
        guard let nonce = value["requestNonce"] as? String,
              let decoded = try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                nonce,
                expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
              ),
              let expectation = outstanding?.matching(requestNonce: decoded)
        else {
            throw BrewMDMEnrollmentResponseTrustError.invalidResponse
        }
        let verified = try verify(value, expectation: expectation)
        if ["revoked", "terminal-without-binding"].contains(
            verified["disposition"] as? String
        ) {
            guard let bindingStore else {
                throw BrewMDMEnrollmentResponseTrustError.unavailable
            }
            do {
                try bindingStore.recordVerifiedZeroUseTerminal(response)
            } catch {
                throw BrewMDMEnrollmentResponseTrustError.persistence
            }
        }
        return verified
    }

    package func releaseAfterDurableTerminal() throws {
        guard let bindingStore else {
            throw BrewMDMEnrollmentResponseTrustError.unavailable
        }
        do {
            try bindingStore.releaseAfterVerifiedTerminal()
        } catch let error as BrewMDMPreauthorisedPrepareBindingError {
            // Preserve the closed local class for diagnostics. XPC still returns custody-unavailable.
            throw error
        } catch {
            throw BrewMDMEnrollmentResponseTrustError.persistence
        }
    }

    package func verify(
        _ response: Data,
        expectation: BrewMDMPreauthorisedResponseExpectation
    ) throws -> [String: Any] {
        try verify(decode(response), expectation: expectation)
    }

    private func decode(_ response: Data) throws -> [String: Any] {
        do {
            return try PreauthorisedEnrollmentProtocolV2.decodeTransport(response)
        } catch {
            throw BrewMDMEnrollmentResponseTrustError.invalidResponse
        }
    }

    private func verify(
        _ value: [String: Any],
        expectation: BrewMDMPreauthorisedResponseExpectation
    ) throws -> [String: Any] {
        guard let epochNumber = value["signingKeyEpoch"] as? NSNumber else {
            throw BrewMDMEnrollmentResponseTrustError.invalidResponse
        }
        let epoch = epochNumber.uint64Value
        guard expectation.declaredEpochs.contains(epoch) else {
            throw BrewMDMEnrollmentResponseTrustError.unknownEpoch
        }
        let snapshot = try trust.trustSnapshot()
        guard let serverPublicKey = snapshot.pinsByEpoch[epoch] else {
            throw BrewMDMEnrollmentResponseTrustError.unknownEpoch
        }
        let expectedFingerprint = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: expectation.publicKeyX963))
        )
        guard value["instanceId"] as? String == expectation.instanceId,
              value["authorizationId"] as? String == expectation.authorizationId,
              value["keyFingerprint"] as? String == expectedFingerprint,
              value["prepareAttemptNonce"] as? String
                == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    expectation.prepareAttemptNonce
                ),
              value["requestNonce"] as? String
                == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    expectation.requestNonce
                ),
              value["endpointUpdateVariant"] as? String == expectation.endpointUpdateVariant,
              value["proposedDeviceName"] as? String == expectation.proposedDeviceName,
              value["publicKey"] as? String
                == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    expectation.publicKeyX963
                ),
              value["requestMode"] as? String == expectation.mode.rawValue,
              (try? PreauthorisedEnrollmentProtocolV2.verifyResponse(
                publicKey: serverPublicKey,
                value: value
              )) == true
        else {
            throw BrewMDMEnrollmentResponseTrustError.invalidResponse
        }
        return value
    }
}
