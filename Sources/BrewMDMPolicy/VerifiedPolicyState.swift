import BrewMDMProtocol
import CryptoKit
import Foundation

package struct VerifiedPinnedPolicyTrust: Equatable, Sendable {
    package let instanceId: String
    package let deviceId: String
    package let pinnedRootEpoch: UInt64
    package let pinnedRootPublicKey: String
    package let pinnedRootFingerprint: String

    package var protocolValue: PolicyPinnedTrustV2 {
        PolicyPinnedTrustV2(
            instanceId: instanceId,
            deviceId: deviceId,
            policyKeyEpoch: pinnedRootEpoch,
            policyRootPublicKey: pinnedRootPublicKey,
            policyRootFingerprint: pinnedRootFingerprint
        )
    }

    fileprivate init(_ value: PolicyPinnedTrustV2) {
        instanceId = value.instanceId
        deviceId = value.deviceId
        pinnedRootEpoch = value.policyKeyEpoch
        pinnedRootPublicKey = value.policyRootPublicKey
        pinnedRootFingerprint = value.policyRootFingerprint
    }
}

package struct VerifiedCachedPolicyVerificationIdentity: Equatable, Sendable {
    package let instanceId: String
    package let deviceId: String
    package let signingKeyEpoch: UInt64
    package let rootPublicKey: String
    package let rootFingerprint: String

    fileprivate init(_ value: PolicyPinnedTrustV2) {
        instanceId = value.instanceId
        deviceId = value.deviceId
        signingKeyEpoch = value.policyKeyEpoch
        rootPublicKey = value.policyRootPublicKey
        rootFingerprint = value.policyRootFingerprint
    }

    fileprivate init(
        instanceId: String,
        deviceId: String,
        signingKeyEpoch: UInt64,
        rootPublicKey: String,
        rootFingerprint: String
    ) {
        self.instanceId = instanceId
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
    /// The version is persisted by the last-known-good record variant.
    package let protocolVersion: UInt8
    package let payload: EffectivePolicyPayloadV2
    /// Derived from the signed canonical payload, never a separate on-disk flag.
    package let localHomebrewWrites: LocalHomebrewWritesV1?
    package let versionCeilings: [VersionCeilingV1]?
    /// Advisory metadata derived from a verified v9 payload, never an enforcement term.
    let v9VersionLockAssignment: VersionLockAssignmentV1?
    /// The signed managed tap list of a v12 policy, possibly empty. Nil for every
    /// other version, which grants no managed tap trust.
    package let tapTrust: [TapTrustEntryV1]?

    fileprivate init(
        verificationIdentity: VerifiedCachedPolicyVerificationIdentity,
        cachedPolicySigningEpoch: UInt64,
        baselineRevision: UInt64,
        effectiveRevision: UInt64,
        authenticatedEnvelopeBytes: Data,
        authenticatedEnvelopeDigest: String,
        canonicalPayloadBytes: Data,
        canonicalPayloadDigest: String,
        protocolVersion: UInt8,
        payload: EffectivePolicyPayloadV2,
        localHomebrewWrites: LocalHomebrewWritesV1?,
        versionCeilings: [VersionCeilingV1]?,
        v9VersionLockAssignment: VersionLockAssignmentV1?,
        tapTrust: [TapTrustEntryV1]?
    ) {
        self.verificationIdentity = verificationIdentity
        self.cachedPolicySigningEpoch = cachedPolicySigningEpoch
        self.baselineRevision = baselineRevision
        self.effectiveRevision = effectiveRevision
        self.authenticatedEnvelopeBytes = authenticatedEnvelopeBytes
        self.authenticatedEnvelopeDigest = authenticatedEnvelopeDigest
        self.canonicalPayloadBytes = canonicalPayloadBytes
        self.canonicalPayloadDigest = canonicalPayloadDigest
        self.protocolVersion = protocolVersion
        self.payload = payload
        self.localHomebrewWrites = localHomebrewWrites
        self.versionCeilings = versionCeilings
        self.v9VersionLockAssignment = v9VersionLockAssignment
        self.tapTrust = tapTrust
    }
}

extension VerifiedPolicyLastKnownGood {
    /// The lasting terms of the accepted v12 policy, for tap trust evidence. Nil
    /// for any other version. `original` is the enrolment the caller started
    /// with and `current` the one it has just read again.
    package func standingPolicy(
        original: D8EnrolmentBinding, current: D8EnrolmentBinding
    ) throws -> StandingPolicyV12? {
        guard protocolVersion == UInt8(CombinedPolicyV12.protocolVersion) else { return nil }
        let standing = try EffectivePolicyProtocolV12.authenticateStanding(
            VerifiedPolicyStateCodec.combinedPolicyBytes(self), capabilities: CombinedPolicyV12.readerSet,
            original: original, independentlyVerifiedCurrent: current,
            pinned: PolicyPinnedTrustV2(
                instanceId: verificationIdentity.instanceId, deviceId: verificationIdentity.deviceId,
                policyKeyEpoch: verificationIdentity.signingKeyEpoch,
                policyRootPublicKey: verificationIdentity.rootPublicKey,
                policyRootFingerprint: verificationIdentity.rootFingerprint
            )
        )
        guard standing.identity.authenticatedEnvelopeDigest == authenticatedEnvelopeDigest else {
            throw VerifiedPolicyStateCodecError.invalidState
        }
        return standing
    }
}

package enum VerifiedPolicyState: Equatable, Sendable {
    case trustOnly(VerifiedPinnedPolicyTrust)
    case lastKnownGood(VerifiedPinnedPolicyTrust, VerifiedPolicyLastKnownGood)

    package var pinnedTrust: PolicyPinnedTrustV2 {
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
    private static let magic = Data("BMDMPS02".utf8)
    package static let maximumSafeInteger = EffectivePolicyV2Generated.maximumSafeInteger
    package static let maximumAuthenticatedEnvelopeBytes = EffectivePolicyV2Generated.outerIngressBytes
    package static let maximumRecordBytes = EffectivePolicyV2Generated.outerIngressBytes
        + EffectivePolicyV2Generated.canonicalPayloadBytes
    package static let payloadDigestBytes = EffectivePolicyV2Generated.payloadDigestBytes
    package static let signatureTextBytes = EffectivePolicyV2Generated.p1363SignatureTextBytes
    package static let maximumSignatures = EffectivePolicyV2Generated.maximumSignatures
    package static let signedFrameCount = EffectivePolicyV2Generated.effectivePolicySignedFrames
    package static let uuidBytes = EffectivePolicyV2Generated.uuidBytes
    package static let uuidTextBytes = EffectivePolicyV2Generated.uuidTextBytes
    private static let trustOnlyTags: [UInt8] = [1, 2, 3, 4, 5]
    private static let lastKnownGoodTags: [UInt8] = Array(1...14)

    package static func makeTrustOnly(
        pinnedTrust: PolicyPinnedTrustV2
    ) throws -> VerifiedPolicyState {
        try validatePinnedTrust(pinnedTrust)
        return .trustOnly(VerifiedPinnedPolicyTrust(pinnedTrust))
    }

    package static func makeLastKnownGood(
        pinnedTrust: PolicyPinnedTrustV2,
        envelope: EffectivePolicyEnvelopeV2
    ) throws -> VerifiedPolicyState {
        try makeLastKnownGood(
            pinnedTrust: pinnedTrust,
            candidate: TolerantEffectivePolicyEnvelope(envelope: envelope)
        )
    }

    package static func makeLastKnownGood(
        pinnedTrust: PolicyPinnedTrustV2,
        candidate: TolerantEffectivePolicyEnvelope
    ) throws -> VerifiedPolicyState {
        try makeLastKnownGood(
            pinnedTrust: pinnedTrust, candidate: candidate, v9Capabilities: MacEffectivePolicyReader.v9Capabilities
        )
    }

    static func makeLastKnownGood(
        pinnedTrust: PolicyPinnedTrustV2,
        candidate: TolerantEffectivePolicyEnvelope,
        v9Capabilities: Set<String>
    ) throws -> VerifiedPolicyState {
        try validatePinnedTrust(pinnedTrust)
        let envelope = candidate.envelope
        if candidate.protocolVersion == UInt8(ScriptAuthorityV3.protocolVersion) {
            guard let raw = candidate.originalBytes,
                  let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down))
            else { throw VerifiedPolicyStateCodecError.invalidState }
            let authenticated = try EffectivePolicyProtocolV11.authenticate(
                raw, capabilities: ScriptAuthorityV3.readerSet, pinned: pinnedTrust, now: now
            )
            guard authenticated.identity.authenticatedEnvelopeDigest == digest(candidate.authenticatedEnvelopeBytes)
            else { throw VerifiedPolicyStateCodecError.invalidState }
        }
        if candidate.protocolVersion == UInt8(CombinedPolicyV12.protocolVersion) {
            guard let raw = candidate.originalBytes,
                  let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down))
            else { throw VerifiedPolicyStateCodecError.invalidState }
            let authenticated = try EffectivePolicyProtocolV12.authenticate(
                raw, capabilities: CombinedPolicyV12.readerSet, pinned: pinnedTrust, now: now
            )
            guard authenticated.identity.authenticatedEnvelopeDigest == digest(candidate.authenticatedEnvelopeBytes)
            else { throw VerifiedPolicyStateCodecError.invalidState }
        }
        guard envelope.instanceId == pinnedTrust.instanceId,
              envelope.deviceId == pinnedTrust.deviceId,
              envelope.signingKeyEpoch == pinnedTrust.policyKeyEpoch,
              try verify(candidate, publicKey: pinnedTrust.policyRootPublicKey, v9Capabilities: v9Capabilities)
        else {
            throw VerifiedPolicyStateCodecError.invalidState
        }
        let lastKnownGood = VerifiedPolicyLastKnownGood(
            verificationIdentity: VerifiedCachedPolicyVerificationIdentity(pinnedTrust),
            cachedPolicySigningEpoch: envelope.signingKeyEpoch,
            baselineRevision: envelope.baselineRevision,
            effectiveRevision: envelope.effectiveRevision,
            authenticatedEnvelopeBytes: candidate.authenticatedEnvelopeBytes,
            authenticatedEnvelopeDigest: digest(candidate.authenticatedEnvelopeBytes),
            canonicalPayloadBytes: candidate.canonicalPayloadBytes,
            canonicalPayloadDigest: digest(candidate.canonicalPayloadBytes),
            protocolVersion: candidate.protocolVersion,
            payload: envelope.payload,
            localHomebrewWrites: candidate.v12Payload?.localHomebrewWrites
                ?? candidate.v11Payload?.localHomebrewWrites ?? candidate.v9Envelope?.payload.localHomebrewWrites,
            versionCeilings: candidate.v12Payload?.versionCeilings
                ?? candidate.v11Payload?.versionCeilings ?? candidate.v9Envelope?.payload.versionCeilings,
            v9VersionLockAssignment: candidate.v12Payload?.versionLockAssignment
                ?? candidate.v11Payload?.versionLockAssignment ?? candidate.v9Envelope?.payload.versionLockAssignment,
            tapTrust: candidate.v12Payload?.tapTrust
        )
        let state = VerifiedPolicyState.lastKnownGood(
            VerifiedPinnedPolicyTrust(pinnedTrust),
            lastKnownGood
        )
        try validate(state, v9Capabilities: v9Capabilities)
        return state
    }

    package static func transition(
        _ state: VerifiedPolicyState,
        to pinnedTrust: PolicyPinnedTrustV2
    ) throws -> VerifiedPolicyState {
        try validate(state)
        try validatePinnedTrust(pinnedTrust)
        let previous = state.pinnedTrust
        guard previous.instanceId == pinnedTrust.instanceId,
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
        try encode(state, v9Capabilities: MacEffectivePolicyReader.v9Capabilities)
    }

    static func encode(_ state: VerifiedPolicyState, v9Capabilities: Set<String>) throws -> Data {
        try validate(state, v9Capabilities: v9Capabilities)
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
            switch cached.protocolVersion {
            case 2, 3, UInt8(effectivePolicyProtocolVersionV9), UInt8(ScriptAuthorityV3.protocolVersion),
                 UInt8(CombinedPolicyV12.protocolVersion):
                variant = cached.protocolVersion
            default: throw VerifiedPolicyStateCodecError.invalidState
            }
        }

        var fields: [(UInt8, Data)] = [
            (1, Data(trust.instanceId.utf8)),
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
        try decode(bytes, v9Capabilities: MacEffectivePolicyReader.v9Capabilities)
    }

    static func decode(_ bytes: Data, v9Capabilities: Set<String>) throws -> VerifiedPolicyState {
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
        case 2, 3, UInt8(effectivePolicyProtocolVersionV9), UInt8(ScriptAuthorityV3.protocolVersion),
             UInt8(CombinedPolicyV12.protocolVersion):
            expectedTags = lastKnownGoodTags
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

        let pinnedTrust = PolicyPinnedTrustV2(
            instanceId: try string(fields[1]),
            deviceId: try string(fields[2]),
            policyKeyEpoch: try uint64(fields[3]),
            policyRootPublicKey: try string(fields[4]),
            policyRootFingerprint: try string(fields[5])
        )
        let state: VerifiedPolicyState
        if variant == 1 {
            state = try makeTrustOnly(pinnedTrust: pinnedTrust)
        } else {
            let identity = VerifiedCachedPolicyVerificationIdentity(
                instanceId: pinnedTrust.instanceId,
                deviceId: pinnedTrust.deviceId,
                signingKeyEpoch: try uint64(fields[6]),
                rootPublicKey: try string(fields[13]),
                rootFingerprint: try string(fields[14])
            )
            let baselineRevision = try uint64(fields[7])
            let effectiveRevision = try uint64(fields[8])
            let envelopeBytes = try field(fields[9])
            let payloadBytes = try field(fields[11])
            let payloadDigest = try string(fields[12])
            guard payloadDigest == digest(payloadBytes) else { throw VerifiedPolicyStateCodecError.invalidState }
            // Authenticate the committed bytes before reconstructing their projection.
            // Canonical re-encoding below also checks active or predecessor root custody.
            try validateAuthenticatedEnvelope(
                envelopeBytes, identity: identity,
                coordinates: EnvelopeCoordinates(version: variant, baseline: baselineRevision, effective: effectiveRevision),
                payload: (payloadDigest, payloadBytes.count)
            )
            let projected = try TolerantEffectivePolicyEnvelope.projectKnownPayload(
                from: payloadBytes, protocolVersion: variant, v9Capabilities: v9Capabilities
            )
            state = .lastKnownGood(
                VerifiedPinnedPolicyTrust(pinnedTrust),
                VerifiedPolicyLastKnownGood(
                    verificationIdentity: identity,
                    cachedPolicySigningEpoch: identity.signingKeyEpoch,
                    baselineRevision: baselineRevision,
                    effectiveRevision: effectiveRevision,
                    authenticatedEnvelopeBytes: envelopeBytes,
                    authenticatedEnvelopeDigest: try string(fields[10]),
                    canonicalPayloadBytes: payloadBytes,
                    canonicalPayloadDigest: payloadDigest,
                    protocolVersion: variant,
                    payload: projected.payload,
                    localHomebrewWrites: projected.localHomebrewWrites,
                    versionCeilings: projected.versionCeilings,
                    v9VersionLockAssignment: variant >= UInt8(effectivePolicyProtocolVersionV9)
                        ? projected.versionLockAssignment : nil,
                    tapTrust: projected.tapTrust
                )
            )
        }
        guard try encode(state, v9Capabilities: v9Capabilities) == bytes else {
            throw VerifiedPolicyStateCodecError.malformedRecord
        }
        return state
    }

    private static func validate(
        _ state: VerifiedPolicyState,
        v9Capabilities: Set<String> = MacEffectivePolicyReader.v9Capabilities
    ) throws {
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
        guard verificationIdentity.instanceId == pinnedTrust.instanceId,
              verificationIdentity.deviceId == pinnedTrust.deviceId,
              verificationIdentity.signingKeyEpoch == lastKnownGood.cachedPolicySigningEpoch,
              matchesActiveIdentity || retainedPredecessorIdentity,
              lastKnownGood.cachedPolicySigningEpoch <= maximumSafeInteger,
              lastKnownGood.baselineRevision <= maximumSafeInteger,
              lastKnownGood.effectiveRevision <= maximumSafeInteger,
              lastKnownGood.authenticatedEnvelopeBytes.count <= maximumAuthenticatedEnvelopeBytes,
              lastKnownGood.canonicalPayloadBytes.count <= EffectivePolicyV2Generated.canonicalPayloadBytes,
              lastKnownGood.authenticatedEnvelopeDigest == digest(lastKnownGood.authenticatedEnvelopeBytes),
              lastKnownGood.canonicalPayloadDigest == digest(lastKnownGood.canonicalPayloadBytes)
        else { throw VerifiedPolicyStateCodecError.invalidState }
        try validateAuthenticatedEnvelope(
            lastKnownGood.authenticatedEnvelopeBytes, identity: verificationIdentity,
            coordinates: EnvelopeCoordinates(
                version: lastKnownGood.protocolVersion, baseline: lastKnownGood.baselineRevision,
                effective: lastKnownGood.effectiveRevision
            ),
            payload: (lastKnownGood.canonicalPayloadDigest, lastKnownGood.canonicalPayloadBytes.count)
        )
        let projected = try TolerantEffectivePolicyEnvelope.projectKnownPayload(
            from: lastKnownGood.canonicalPayloadBytes, protocolVersion: lastKnownGood.protocolVersion,
            v9Capabilities: v9Capabilities
        )
        let v9Assignment = lastKnownGood.protocolVersion >= UInt8(effectivePolicyProtocolVersionV9)
            ? projected.versionLockAssignment : nil
        guard projected.payload == lastKnownGood.payload,
              projected.localHomebrewWrites == lastKnownGood.localHomebrewWrites,
              projected.versionCeilings == lastKnownGood.versionCeilings,
              v9Assignment == lastKnownGood.v9VersionLockAssignment,
              projected.tapTrust == lastKnownGood.tapTrust,
              projected.versionLockAssignment?.effectiveRevision == lastKnownGood.effectiveRevision
                || projected.versionLockAssignment == nil
        else { throw VerifiedPolicyStateCodecError.invalidState }
    }

    private static func validatePinnedTrust(_ trust: PolicyPinnedTrustV2) throws {
        guard isCanonicalUUID(trust.instanceId),
              isCanonicalUUID(trust.deviceId),
              trust.policyKeyEpoch <= maximumSafeInteger,
              try EffectivePolicyProtocolV2.keyFingerprint(trust.policyRootPublicKey) == trust.policyRootFingerprint
        else { throw VerifiedPolicyStateCodecError.invalidState }
    }

    private static func validateVerificationIdentity(
        _ identity: VerifiedCachedPolicyVerificationIdentity
    ) throws {
        guard isCanonicalUUID(identity.instanceId),
              isCanonicalUUID(identity.deviceId),
              identity.signingKeyEpoch <= maximumSafeInteger,
              try EffectivePolicyProtocolV2.keyFingerprint(identity.rootPublicKey)
                  == identity.rootFingerprint
        else { throw VerifiedPolicyStateCodecError.invalidState }
    }

    private struct EnvelopeCoordinates {
        let version: UInt8
        let baseline: UInt64
        let effective: UInt64
    }

    private static func validateAuthenticatedEnvelope(
        _ bytes: Data,
        identity: VerifiedCachedPolicyVerificationIdentity,
        coordinates: EnvelopeCoordinates,
        payload: (digest: String, count: Int)
    ) throws {
        // Cache coordinates are untrusted until the signature and key binding pass.
        guard isCanonicalUUID(identity.instanceId), isCanonicalUUID(identity.deviceId),
              bytes.count <= maximumAuthenticatedEnvelopeBytes,
              payload.count <= EffectivePolicyV2Generated.canonicalPayloadBytes
        else { throw VerifiedPolicyStateCodecError.invalidState }
        let (frames, signatureOffset) = try decodeFramePrefix(bytes, count: signedFrameCount)
        let issuedAt = try uint64(frames[7])
        guard frames[0] == Data(EffectivePolicyProtocolV2.effectivePolicyDomain.utf8),
              frames[1] == Data([coordinates.version]),
              frames[2] == canonicalUUIDBytes(identity.instanceId),
              frames[3] == canonicalUUIDBytes(identity.deviceId),
              try uint64(frames[4]) == coordinates.baseline,
              try uint64(frames[5]) == coordinates.effective,
              try uint64(frames[6]) == identity.signingKeyEpoch,
              issuedAt <= maximumSafeInteger,
              frames[8] == (try DeviceAuthenticationProtocolV1.decodeCanonicalBase64URL(
                  payload.digest,
                  expectedByteCount: payloadDigestBytes
              )),
              try uint64(frames[9]) == UInt64(payload.count)
        else { throw VerifiedPolicyStateCodecError.invalidState }
        let signatures = try validateCanonicalSignatures(
            Data(bytes[signatureOffset...]), cachedPolicySigningEpoch: identity.signingKeyEpoch
        )
        guard coordinates.version < UInt8(ScriptAuthorityV3.protocolVersion) || signatures.count == 1,
              let signature = signatures.last,
              signature.epoch == identity.signingKeyEpoch,
              try verify(
                publicKey: identity.rootPublicKey,
                signature: signature.signature,
                signedBytes: Data(bytes[..<signatureOffset])
              )
        else { throw VerifiedPolicyStateCodecError.invalidState }
    }

    /// Rebuilds the signed v12 envelope from the verified cache, which keeps
    /// every signed term but not the received text. The protocol codec then
    /// verifies the signature again, so a wrong rebuild cannot pass.
    fileprivate static func combinedPolicyBytes(_ cached: VerifiedPolicyLastKnownGood) throws -> Data {
        let bytes = cached.authenticatedEnvelopeBytes
        let (frames, signatureOffset) = try decodeFramePrefix(bytes, count: signedFrameCount)
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": CombinedPolicyV12.policySchemaId,
            "protocolVersion": CombinedPolicyV12.protocolVersion,
            "instanceId": cached.verificationIdentity.instanceId,
            "deviceId": cached.verificationIdentity.deviceId,
            "baselineRevision": cached.baselineRevision,
            "effectiveRevision": cached.effectiveRevision,
            "signingKeyEpoch": cached.cachedPolicySigningEpoch,
            "issuedAt": uint64(frames[7]),
            "payload": JSONSerialization.jsonObject(with: cached.canonicalPayloadBytes),
            "canonicalPayloadSha256": cached.canonicalPayloadDigest,
            "canonicalPayloadLength": cached.canonicalPayloadBytes.count,
            "signatures": JSONSerialization.jsonObject(with: Data(bytes[signatureOffset...])),
        ] as [String: Any], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func authenticatedEnvelopeBytes(
        _ envelope: EffectivePolicyEnvelopeV2
    ) throws -> Data {
        var result = try EffectivePolicyProtocolV2.buildSignedBytes(envelope)
        let signatures = envelope.signatures.map {
            "{\"epoch\":\($0.epoch),\"signature\":\"\($0.signature)\"}"
        }.joined(separator: ",")
        result.append(Data("[\(signatures)]".utf8))
        return result
    }

    private static func verify(
        _ candidate: TolerantEffectivePolicyEnvelope, publicKey: String, v9Capabilities: Set<String>
    ) throws -> Bool {
        if let v9 = candidate.v9Envelope {
            return try EffectivePolicyProtocolV9.verifyEffectivePolicyV9(
                v9, publicKey: publicKey, capabilities: v9Capabilities
            )
        }
        guard let signature = candidate.envelope.signatures.last,
              signature.epoch == candidate.envelope.signingKeyEpoch else { return false }
        return try verify(publicKey: publicKey, signature: signature.signature, signedBytes: candidate.signedBytes)
    }

    private static func verify(
        publicKey: String,
        signature: String,
        signedBytes: Data
    ) throws -> Bool {
        let key = try P256.Signing.PublicKey(
            x963Representation: DeviceAuthenticationProtocolV1.validateP256PublicKey(publicKey)
        )
        let value = try P256.Signing.ECDSASignature(
            rawRepresentation: DeviceAuthenticationProtocolV1.validateP1363Signature(signature)
        )
        return key.isValidSignature(value, for: signedBytes)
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
    ) throws -> [EffectivePolicySignatureV2] {
        let bytes = Array(data)
        var offset = 0
        guard consume(Data("[".utf8), in: bytes, offset: &offset) else {
            throw VerifiedPolicyStateCodecError.invalidState
        }
        var epochs: [UInt64] = []
        var signatures: [EffectivePolicySignatureV2] = []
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
            guard offset - signatureStart == signatureTextBytes,
                  let signature = String(
                      bytes: bytes[signatureStart..<offset],
                      encoding: .utf8
                  ),
                  consume(Data("\"}".utf8), in: bytes, offset: &offset)
            else { throw VerifiedPolicyStateCodecError.invalidState }
            _ = try DeviceAuthenticationProtocolV1.validateP1363Signature(signature)
            epochs.append(epoch)
            signatures.append(EffectivePolicySignatureV2(epoch: epoch, signature: signature))
            guard epochs.count <= maximumSignatures else {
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
        guard bytes.count == uuidTextBytes else { return false }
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

    private static func canonicalUUIDBytes(_ value: String) -> Data {
        let hexadecimal = value.utf8.filter { $0 != 0x2D }
        var output = Data()
        output.reserveCapacity(uuidBytes)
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
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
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
