import BrewMDMProtocol
import CryptoKit
import Foundation

package struct VerifiedPinnedPolicyTrust: Equatable, Sendable {
    package let organizationId: String
    package let deviceId: String
    package let pinnedRootEpoch: UInt64
    package let pinnedRootPublicKey: String
    package let pinnedRootFingerprint: String

    package var protocolValue: PolicyPinnedTrustV1 {
        PolicyPinnedTrustV1(
            organizationId: organizationId,
            deviceId: deviceId,
            policyKeyEpoch: pinnedRootEpoch,
            policyRootPublicKey: pinnedRootPublicKey,
            policyRootFingerprint: pinnedRootFingerprint
        )
    }

    fileprivate init(_ value: PolicyPinnedTrustV1) {
        organizationId = value.organizationId
        deviceId = value.deviceId
        pinnedRootEpoch = value.policyKeyEpoch
        pinnedRootPublicKey = value.policyRootPublicKey
        pinnedRootFingerprint = value.policyRootFingerprint
    }
}

package struct VerifiedCachedPolicyVerificationIdentity: Equatable, Sendable {
    package let organizationId: String
    package let deviceId: String
    package let signingKeyEpoch: UInt64
    package let rootPublicKey: String
    package let rootFingerprint: String

    fileprivate init(_ value: PolicyPinnedTrustV1) {
        organizationId = value.organizationId
        deviceId = value.deviceId
        signingKeyEpoch = value.policyKeyEpoch
        rootPublicKey = value.policyRootPublicKey
        rootFingerprint = value.policyRootFingerprint
    }

    fileprivate init(
        organizationId: String,
        deviceId: String,
        signingKeyEpoch: UInt64,
        rootPublicKey: String,
        rootFingerprint: String
    ) {
        self.organizationId = organizationId
        self.deviceId = deviceId
        self.signingKeyEpoch = signingKeyEpoch
        self.rootPublicKey = rootPublicKey
        self.rootFingerprint = rootFingerprint
    }
}

package struct VerifiedPolicyLastKnownGood: Equatable, Sendable {
    package let verificationIdentity: VerifiedCachedPolicyVerificationIdentity
    package let cachedPolicySigningEpoch: UInt64
    package let baselineRevision: UInt64
    package let effectiveRevision: UInt64
    package let authenticatedEnvelopeBytes: Data
    package let authenticatedEnvelopeDigest: String
    package let canonicalPayloadBytes: Data
    package let canonicalPayloadDigest: String
    package let payload: EffectivePolicyPayloadV1

    fileprivate init(
        verificationIdentity: VerifiedCachedPolicyVerificationIdentity,
        cachedPolicySigningEpoch: UInt64,
        baselineRevision: UInt64,
        effectiveRevision: UInt64,
        authenticatedEnvelopeBytes: Data,
        authenticatedEnvelopeDigest: String,
        canonicalPayloadBytes: Data,
        canonicalPayloadDigest: String,
        payload: EffectivePolicyPayloadV1
    ) {
        self.verificationIdentity = verificationIdentity
        self.cachedPolicySigningEpoch = cachedPolicySigningEpoch
        self.baselineRevision = baselineRevision
        self.effectiveRevision = effectiveRevision
        self.authenticatedEnvelopeBytes = authenticatedEnvelopeBytes
        self.authenticatedEnvelopeDigest = authenticatedEnvelopeDigest
        self.canonicalPayloadBytes = canonicalPayloadBytes
        self.canonicalPayloadDigest = canonicalPayloadDigest
        self.payload = payload
    }
}

package enum VerifiedPolicyState: Equatable, Sendable {
    case trustOnly(VerifiedPinnedPolicyTrust)
    case lastKnownGood(VerifiedPinnedPolicyTrust, VerifiedPolicyLastKnownGood)

    package var pinnedTrust: PolicyPinnedTrustV1 {
        switch self {
        case .trustOnly(let trust), .lastKnownGood(let trust, _):
            trust.protocolValue
        }
    }

    package var lastKnownGood: VerifiedPolicyLastKnownGood? {
        switch self {
        case .trustOnly:
            nil
        case .lastKnownGood(_, let lastKnownGood):
            lastKnownGood
        }
    }
}

package enum VerifiedPolicyStateCodecError: String, Error, Equatable, Sendable {
    case malformedRecord = "malformed-policy-state"
    case limitExceeded = "policy-state-limit-exceeded"
    case invalidState = "invalid-policy-state"
}

package enum VerifiedPolicyStateCodec {
    private static let magic = Data("BMDMPS01".utf8)
    private static let maximumSafeInteger: UInt64 = 9_007_199_254_740_991
    private static let maximumAuthenticatedEnvelopeBytes = 4_096
    private static let maximumRecordBytes = EffectivePolicyProtocolV1.maximumBytes + 8_192
    private static let trustOnlyTags: [UInt8] = [1, 2, 3, 4, 5]
    private static let lastKnownGoodTags: [UInt8] = Array(1...14)

    package static func makeTrustOnly(
        pinnedTrust: PolicyPinnedTrustV1
    ) throws -> VerifiedPolicyState {
        try validatePinnedTrust(pinnedTrust)
        return .trustOnly(VerifiedPinnedPolicyTrust(pinnedTrust))
    }

    package static func makeLastKnownGood(
        pinnedTrust: PolicyPinnedTrustV1,
        envelope: EffectivePolicyEnvelopeV1
    ) throws -> VerifiedPolicyState {
        try validatePinnedTrust(pinnedTrust)
        guard try EffectivePolicyProtocolV1.verifyEffectivePolicy(envelope, pinned: pinnedTrust) else {
            throw VerifiedPolicyStateCodecError.invalidState
        }
        let authenticatedEnvelopeBytes = try authenticatedEnvelopeBytes(envelope)
        let canonicalPayloadBytes = try EffectivePolicyProtocolV1.canonicalPayloadBytes(envelope.payload)
        let lastKnownGood = VerifiedPolicyLastKnownGood(
            verificationIdentity: VerifiedCachedPolicyVerificationIdentity(pinnedTrust),
            cachedPolicySigningEpoch: envelope.signingKeyEpoch,
            baselineRevision: envelope.baselineRevision,
            effectiveRevision: envelope.effectiveRevision,
            authenticatedEnvelopeBytes: authenticatedEnvelopeBytes,
            authenticatedEnvelopeDigest: digest(authenticatedEnvelopeBytes),
            canonicalPayloadBytes: canonicalPayloadBytes,
            canonicalPayloadDigest: digest(canonicalPayloadBytes),
            payload: envelope.payload
        )
        let state = VerifiedPolicyState.lastKnownGood(
            VerifiedPinnedPolicyTrust(pinnedTrust),
            lastKnownGood
        )
        try validate(state)
        return state
    }

    package static func transition(
        _ state: VerifiedPolicyState,
        to pinnedTrust: PolicyPinnedTrustV1
    ) throws -> VerifiedPolicyState {
        try validate(state)
        try validatePinnedTrust(pinnedTrust)
        let previous = state.pinnedTrust
        guard previous.organizationId == pinnedTrust.organizationId,
              previous.deviceId == pinnedTrust.deviceId,
              previous.policyKeyEpoch < maximumSafeInteger,
              pinnedTrust.policyKeyEpoch == previous.policyKeyEpoch + 1,
              pinnedTrust.policyRootPublicKey != previous.policyRootPublicKey,
              pinnedTrust.policyRootFingerprint != previous.policyRootFingerprint
        else { throw VerifiedPolicyStateCodecError.invalidState }
        if let lastKnownGood = state.lastKnownGood {
            guard lastKnownGood.verificationIdentity.signingKeyEpoch == previous.policyKeyEpoch else {
                throw VerifiedPolicyStateCodecError.invalidState
            }
        }

        let verifiedTrust = VerifiedPinnedPolicyTrust(pinnedTrust)
        let successor: VerifiedPolicyState
        switch state {
        case .trustOnly:
            successor = .trustOnly(verifiedTrust)
        case .lastKnownGood(_, let lastKnownGood):
            successor = .lastKnownGood(verifiedTrust, lastKnownGood)
        }
        try validate(successor)
        return successor
    }

    package static func encode(_ state: VerifiedPolicyState) throws -> Data {
        try validate(state)
        let trust: VerifiedPinnedPolicyTrust
        let lastKnownGood: VerifiedPolicyLastKnownGood?
        let variant: UInt8
        switch state {
        case .trustOnly(let value):
            trust = value
            lastKnownGood = nil
            variant = 1
        case .lastKnownGood(let value, let cached):
            trust = value
            lastKnownGood = cached
            variant = 2
        }

        var fields: [(UInt8, Data)] = [
            (1, Data(trust.organizationId.utf8)),
            (2, Data(trust.deviceId.utf8)),
            (3, unsigned64(trust.pinnedRootEpoch)),
            (4, Data(trust.pinnedRootPublicKey.utf8)),
            (5, Data(trust.pinnedRootFingerprint.utf8)),
        ]
        if let lastKnownGood {
            let cachedFields: [(UInt8, Data)] = [
                (6, unsigned64(lastKnownGood.cachedPolicySigningEpoch)),
                (7, unsigned64(lastKnownGood.baselineRevision)),
                (8, unsigned64(lastKnownGood.effectiveRevision)),
                (9, lastKnownGood.authenticatedEnvelopeBytes),
                (10, Data(lastKnownGood.authenticatedEnvelopeDigest.utf8)),
                (11, lastKnownGood.canonicalPayloadBytes),
                (12, Data(lastKnownGood.canonicalPayloadDigest.utf8)),
                (13, Data(lastKnownGood.verificationIdentity.rootPublicKey.utf8)),
                (14, Data(lastKnownGood.verificationIdentity.rootFingerprint.utf8)),
            ]
            fields.append(contentsOf: cachedFields)
        }

        var result = magic
        result.append(variant)
        result.append(UInt8(fields.count))
        for (tag, value) in fields {
            guard value.count <= Int(UInt32.max) else {
                throw VerifiedPolicyStateCodecError.limitExceeded
            }
            result.append(tag)
            appendUnsigned32(UInt32(value.count), to: &result)
            result.append(value)
            guard result.count <= maximumRecordBytes else {
                throw VerifiedPolicyStateCodecError.limitExceeded
            }
        }
        return result
    }

    package static func decode(_ bytes: Data) throws -> VerifiedPolicyState {
        guard bytes.count <= maximumRecordBytes else {
            throw VerifiedPolicyStateCodecError.limitExceeded
        }
        guard bytes.count >= 10, bytes.prefix(magic.count) == magic else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }
        let variant = bytes[8]
        let expectedTags: [UInt8]
        switch variant {
        case 1: expectedTags = trustOnlyTags
        case 2: expectedTags = lastKnownGoodTags
        default: throw VerifiedPolicyStateCodecError.malformedRecord
        }
        guard Int(bytes[9]) == expectedTags.count else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }

        var offset = 10
        var fields: [UInt8: Data] = [:]
        for expectedTag in expectedTags {
            guard bytes.count - offset >= 5 else {
                throw VerifiedPolicyStateCodecError.malformedRecord
            }
            let tag = bytes[offset]
            guard tag == expectedTag, fields[tag] == nil else {
                throw VerifiedPolicyStateCodecError.malformedRecord
            }
            let length = try readUnsigned32(bytes, at: offset + 1)
            offset += 5
            guard length <= UInt32(maximumRecordBytes), Int(length) <= bytes.count - offset else {
                throw VerifiedPolicyStateCodecError.malformedRecord
            }
            fields[tag] = Data(bytes[offset..<(offset + Int(length))])
            offset += Int(length)
        }
        guard offset == bytes.count else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }

        let pinnedTrust = PolicyPinnedTrustV1(
            organizationId: try string(fields[1]),
            deviceId: try string(fields[2]),
            policyKeyEpoch: try uint64(fields[3]),
            policyRootPublicKey: try string(fields[4]),
            policyRootFingerprint: try string(fields[5])
        )
        let state: VerifiedPolicyState
        if variant == 1 {
            state = try makeTrustOnly(pinnedTrust: pinnedTrust)
        } else {
            let canonicalPayloadBytes = try field(fields[11])
            let payload = try EffectivePolicyProtocolV1.decodePayload(from: canonicalPayloadBytes)
            guard try EffectivePolicyProtocolV1.canonicalPayloadBytes(payload) == canonicalPayloadBytes else {
                throw VerifiedPolicyStateCodecError.invalidState
            }
            state = .lastKnownGood(
                VerifiedPinnedPolicyTrust(pinnedTrust),
                VerifiedPolicyLastKnownGood(
                    verificationIdentity: VerifiedCachedPolicyVerificationIdentity(
                        organizationId: pinnedTrust.organizationId,
                        deviceId: pinnedTrust.deviceId,
                        signingKeyEpoch: try uint64(fields[6]),
                        rootPublicKey: try string(fields[13]),
                        rootFingerprint: try string(fields[14])
                    ),
                    cachedPolicySigningEpoch: try uint64(fields[6]),
                    baselineRevision: try uint64(fields[7]),
                    effectiveRevision: try uint64(fields[8]),
                    authenticatedEnvelopeBytes: try field(fields[9]),
                    authenticatedEnvelopeDigest: try string(fields[10]),
                    canonicalPayloadBytes: canonicalPayloadBytes,
                    canonicalPayloadDigest: try string(fields[12]),
                    payload: payload
                )
            )
            try validate(state)
        }
        guard try encode(state) == bytes else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }
        return state
    }

    private static func validate(_ state: VerifiedPolicyState) throws {
        let pinnedTrust = state.pinnedTrust
        try validatePinnedTrust(pinnedTrust)
        guard let lastKnownGood = state.lastKnownGood else { return }
        let verificationIdentity = lastKnownGood.verificationIdentity
        try validateVerificationIdentity(verificationIdentity)
        let matchesActiveIdentity = verificationIdentity.signingKeyEpoch
            == pinnedTrust.policyKeyEpoch
            && verificationIdentity.rootPublicKey == pinnedTrust.policyRootPublicKey
            && verificationIdentity.rootFingerprint == pinnedTrust.policyRootFingerprint
        let retainedPredecessorIdentity = verificationIdentity.signingKeyEpoch
            < maximumSafeInteger
            && verificationIdentity.signingKeyEpoch + 1 == pinnedTrust.policyKeyEpoch
            && verificationIdentity.rootPublicKey != pinnedTrust.policyRootPublicKey
            && verificationIdentity.rootFingerprint != pinnedTrust.policyRootFingerprint
        guard verificationIdentity.organizationId == pinnedTrust.organizationId,
              verificationIdentity.deviceId == pinnedTrust.deviceId,
              verificationIdentity.signingKeyEpoch == lastKnownGood.cachedPolicySigningEpoch,
              matchesActiveIdentity || retainedPredecessorIdentity,
              lastKnownGood.cachedPolicySigningEpoch <= maximumSafeInteger,
              lastKnownGood.baselineRevision <= maximumSafeInteger,
              lastKnownGood.effectiveRevision <= maximumSafeInteger,
              lastKnownGood.authenticatedEnvelopeBytes.count <= maximumAuthenticatedEnvelopeBytes,
              lastKnownGood.canonicalPayloadBytes.count <= EffectivePolicyProtocolV1.maximumBytes,
              lastKnownGood.authenticatedEnvelopeDigest == digest(lastKnownGood.authenticatedEnvelopeBytes),
              lastKnownGood.canonicalPayloadDigest == digest(lastKnownGood.canonicalPayloadBytes),
              try EffectivePolicyProtocolV1.canonicalPayloadBytes(lastKnownGood.payload) == lastKnownGood.canonicalPayloadBytes
        else { throw VerifiedPolicyStateCodecError.invalidState }
        try validateAuthenticatedEnvelope(
            lastKnownGood.authenticatedEnvelopeBytes,
            lastKnownGood: lastKnownGood
        )
    }

    private static func validatePinnedTrust(_ trust: PolicyPinnedTrustV1) throws {
        guard isCanonicalUUID(trust.organizationId),
              isCanonicalUUID(trust.deviceId),
              trust.policyKeyEpoch <= maximumSafeInteger,
              try EffectivePolicyProtocolV1.keyFingerprint(trust.policyRootPublicKey) == trust.policyRootFingerprint
        else { throw VerifiedPolicyStateCodecError.invalidState }
    }

    private static func validateVerificationIdentity(
        _ identity: VerifiedCachedPolicyVerificationIdentity
    ) throws {
        guard isCanonicalUUID(identity.organizationId),
              isCanonicalUUID(identity.deviceId),
              identity.signingKeyEpoch <= maximumSafeInteger,
              try EffectivePolicyProtocolV1.keyFingerprint(identity.rootPublicKey)
                  == identity.rootFingerprint
        else { throw VerifiedPolicyStateCodecError.invalidState }
    }

    private static func validateAuthenticatedEnvelope(
        _ bytes: Data,
        lastKnownGood: VerifiedPolicyLastKnownGood
    ) throws {
        let verificationIdentity = lastKnownGood.verificationIdentity
        let (frames, signatureOffset) = try decodeFramePrefix(bytes, count: 10)
        let issuedAt = try uint64(frames[7])
        guard frames[0] == Data(EffectivePolicyProtocolV1.effectivePolicyDomain.utf8),
              frames[1] == Data([1]),
              frames[2] == uuidBytes(verificationIdentity.organizationId),
              frames[3] == uuidBytes(verificationIdentity.deviceId),
              try uint64(frames[4]) == lastKnownGood.baselineRevision,
              try uint64(frames[5]) == lastKnownGood.effectiveRevision,
              try uint64(frames[6]) == lastKnownGood.cachedPolicySigningEpoch,
              issuedAt <= maximumSafeInteger,
              frames[8] == (try DeviceAuthenticationProtocolV1.decodeCanonicalBase64URL(
                  lastKnownGood.canonicalPayloadDigest,
                  expectedByteCount: 32
              )),
              try uint64(frames[9]) == UInt64(lastKnownGood.canonicalPayloadBytes.count)
        else { throw VerifiedPolicyStateCodecError.invalidState }
        let signatures = try validateCanonicalSignatures(
            Data(bytes[signatureOffset...]),
            cachedPolicySigningEpoch: lastKnownGood.cachedPolicySigningEpoch
        )
        let envelope = EffectivePolicyEnvelopeV1(
            organizationId: verificationIdentity.organizationId,
            deviceId: verificationIdentity.deviceId,
            baselineRevision: lastKnownGood.baselineRevision,
            effectiveRevision: lastKnownGood.effectiveRevision,
            signingKeyEpoch: lastKnownGood.cachedPolicySigningEpoch,
            issuedAt: issuedAt,
            payload: lastKnownGood.payload,
            canonicalPayloadSha256: lastKnownGood.canonicalPayloadDigest,
            canonicalPayloadLength: UInt64(lastKnownGood.canonicalPayloadBytes.count),
            signatures: signatures
        )
        guard try EffectivePolicyProtocolV1.verifyEffectivePolicy(
            envelope,
            policyRootPublicKey: verificationIdentity.rootPublicKey
        ) else { throw VerifiedPolicyStateCodecError.invalidState }
    }

    private static func authenticatedEnvelopeBytes(
        _ envelope: EffectivePolicyEnvelopeV1
    ) throws -> Data {
        var result = try EffectivePolicyProtocolV1.buildSignedBytes(envelope)
        let signatures = envelope.signatures.map {
            "{\"epoch\":\($0.epoch),\"signature\":\"\($0.signature)\"}"
        }.joined(separator: ",")
        result.append(Data("[\(signatures)]".utf8))
        return result
    }

    private static func decodeFramePrefix(
        _ bytes: Data,
        count: Int
    ) throws -> (frames: [Data], nextOffset: Int) {
        var offset = 0
        var result: [Data] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            guard bytes.count - offset >= 2 else {
                throw VerifiedPolicyStateCodecError.invalidState
            }
            let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            offset += 2
            guard length <= bytes.count - offset else {
                throw VerifiedPolicyStateCodecError.invalidState
            }
            result.append(Data(bytes[offset..<(offset + length)]))
            offset += length
        }
        return (result, offset)
    }

    private static func validateCanonicalSignatures(
        _ data: Data,
        cachedPolicySigningEpoch: UInt64
    ) throws -> [EffectivePolicySignatureV1] {
        let bytes = Array(data)
        var offset = 0
        guard consume(Data("[".utf8), in: bytes, offset: &offset) else {
            throw VerifiedPolicyStateCodecError.invalidState
        }
        var epochs: [UInt64] = []
        var signatures: [EffectivePolicySignatureV1] = []
        while offset < bytes.count, bytes[offset] != 0x5D {
            if !epochs.isEmpty {
                guard consume(Data(",".utf8), in: bytes, offset: &offset) else {
                    throw VerifiedPolicyStateCodecError.invalidState
                }
            }
            guard consume(Data("{\"epoch\":".utf8), in: bytes, offset: &offset) else {
                throw VerifiedPolicyStateCodecError.invalidState
            }
            let epochStart = offset
            while offset < bytes.count, (0x30...0x39).contains(bytes[offset]) {
                offset += 1
            }
            let epochBytes = bytes[epochStart..<offset]
            guard !epochBytes.isEmpty,
                  epochBytes.count == 1 || epochBytes.first != 0x30,
                  let epochText = String(bytes: epochBytes, encoding: .utf8),
                  let epoch = UInt64(epochText),
                  epoch <= maximumSafeInteger,
                  consume(Data(",\"signature\":\"".utf8), in: bytes, offset: &offset)
            else { throw VerifiedPolicyStateCodecError.invalidState }
            let signatureStart = offset
            while offset < bytes.count, isBase64URL(bytes[offset]) {
                offset += 1
            }
            guard offset - signatureStart == 86,
                  let signature = String(
                      bytes: bytes[signatureStart..<offset],
                      encoding: .utf8
                  ),
                  consume(Data("\"}".utf8), in: bytes, offset: &offset)
            else { throw VerifiedPolicyStateCodecError.invalidState }
            _ = try DeviceAuthenticationProtocolV1.validateP1363Signature(signature)
            epochs.append(epoch)
            signatures.append(EffectivePolicySignatureV1(epoch: epoch, signature: signature))
            guard epochs.count <= 16 else {
                throw VerifiedPolicyStateCodecError.invalidState
            }
        }
        guard consume(Data("]".utf8), in: bytes, offset: &offset),
              offset == bytes.count,
              !epochs.isEmpty,
              epochs == epochs.sorted(),
              Set(epochs).count == epochs.count,
              epochs.last == cachedPolicySigningEpoch
        else { throw VerifiedPolicyStateCodecError.invalidState }
        return signatures
    }

    private static func consume(
        _ expected: Data,
        in bytes: [UInt8],
        offset: inout Int
    ) -> Bool {
        guard expected.count <= bytes.count - offset else { return false }
        let expectedBytes = Array(expected)
        guard bytes[offset..<(offset + expectedBytes.count)].elementsEqual(expectedBytes) else {
            return false
        }
        offset += expectedBytes.count
        return true
    }

    private static func isBase64URL(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte)
            || (0x61...0x7A).contains(byte)
            || (0x30...0x39).contains(byte)
            || byte == 0x2D
            || byte == 0x5F
    }

    private static func isCanonicalUUID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                guard byte == 0x2D else { return false }
            } else {
                guard (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) else {
                    return false
                }
            }
        }
        return true
    }

    private static func uuidBytes(_ value: String) -> Data {
        let hexadecimal = value.utf8.filter { $0 != 0x2D }
        var output = Data()
        output.reserveCapacity(16)
        for offset in stride(from: 0, to: hexadecimal.count, by: 2) {
            let high = hexadecimal[offset]
            let low = hexadecimal[offset + 1]
            output.append(hexadecimalValue(high) << 4 | hexadecimalValue(low))
        }
        return output
    }

    private static func hexadecimalValue(_ byte: UInt8) -> UInt8 {
        byte <= 0x39 ? byte - 0x30 : byte - 0x61 + 10
    }

    private static func digest(_ data: Data) -> String {
        EffectivePolicyProtocolV1.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
    }

    private static func field(_ value: Data?) throws -> Data {
        guard let value else { throw VerifiedPolicyStateCodecError.malformedRecord }
        return value
    }

    private static func string(_ value: Data?) throws -> String {
        guard let value = try? field(value), let result = String(data: value, encoding: .utf8) else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }
        return result
    }

    private static func uint64(_ value: Data?) throws -> UInt64 {
        try uint64(field(value))
    }

    private static func uint64(_ value: Data) throws -> UInt64 {
        guard value.count == 8 else { throw VerifiedPolicyStateCodecError.malformedRecord }
        return value.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func unsigned64(_ value: UInt64) -> Data {
        Data(stride(from: 56, through: 0, by: -8).map {
            UInt8((value >> UInt64($0)) & 0xFF)
        })
    }

    private static func appendUnsigned32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func readUnsigned32(_ data: Data, at offset: Int) throws -> UInt32 {
        guard data.count - offset >= 4 else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }
        return UInt32(data[offset]) << 24
            | UInt32(data[offset + 1]) << 16
            | UInt32(data[offset + 2]) << 8
            | UInt32(data[offset + 3])
    }
}
