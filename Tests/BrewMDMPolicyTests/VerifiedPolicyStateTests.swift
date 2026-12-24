import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing
@testable import BrewMDMPolicy

@Suite("Verified policy state codec")
struct VerifiedPolicyStateTests {
    @Test("state bounds are sourced from the pinned generated v2 constants")
    func consumesGeneratedProtocolBounds() {
        #expect(VerifiedPolicyStateCodec.maximumSafeInteger == EffectivePolicyV2Generated.maximumSafeInteger)
        #expect(VerifiedPolicyStateCodec.maximumAuthenticatedEnvelopeBytes == EffectivePolicyV2Generated.outerIngressBytes)
        #expect(VerifiedPolicyStateCodec.maximumRecordBytes == EffectivePolicyV2Generated.outerIngressBytes + EffectivePolicyV2Generated.canonicalPayloadBytes)
        #expect(VerifiedPolicyStateCodec.payloadDigestBytes == EffectivePolicyV2Generated.payloadDigestBytes)
        #expect(VerifiedPolicyStateCodec.signatureTextBytes == EffectivePolicyV2Generated.p1363SignatureTextBytes)
        #expect(VerifiedPolicyStateCodec.maximumSignatures == EffectivePolicyV2Generated.maximumSignatures)
        #expect(VerifiedPolicyStateCodec.signedFrameCount == EffectivePolicyV2Generated.effectivePolicySignedFrames)
        #expect(VerifiedPolicyStateCodec.uuidBytes == EffectivePolicyV2Generated.uuidBytes)
        #expect(VerifiedPolicyStateCodec.uuidTextBytes == EffectivePolicyV2Generated.uuidTextBytes)
    }

    @Test("trust-only records round trip deterministically with exact pinned trust")
    func trustOnlyRoundTrip() throws {
        let fixture = try signedFixture()
        let state = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: fixture.pinnedTrust)

        let first = try VerifiedPolicyStateCodec.encode(state)
        let decoded = try VerifiedPolicyStateCodec.decode(first)
        let second = try VerifiedPolicyStateCodec.encode(decoded)

        #expect(decoded == state)
        #expect(first == second)
        #expect(decoded.pinnedTrust == fixture.pinnedTrust)
        #expect(decoded.lastKnownGood == nil)
    }

    @Test("last-known-good records retain independent revisions and exact authenticated bytes")
    func lastKnownGoodRoundTrip() throws {
        let fixture = try signedFixture(baselineRevision: 41, effectiveRevision: 7)
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )

        let bytes = try VerifiedPolicyStateCodec.encode(state)
        let decoded = try VerifiedPolicyStateCodec.decode(bytes)
        let lastKnownGood = try #require(decoded.lastKnownGood)

        #expect(decoded == state)
        #expect(lastKnownGood.cachedPolicySigningEpoch == fixture.envelope.signingKeyEpoch)
        #expect(lastKnownGood.verificationIdentity.instanceId == fixture.pinnedTrust.instanceId)
        #expect(lastKnownGood.verificationIdentity.deviceId == fixture.pinnedTrust.deviceId)
        #expect(lastKnownGood.verificationIdentity.signingKeyEpoch == fixture.pinnedTrust.policyKeyEpoch)
        #expect(lastKnownGood.verificationIdentity.rootPublicKey == fixture.pinnedTrust.policyRootPublicKey)
        #expect(lastKnownGood.verificationIdentity.rootFingerprint == fixture.pinnedTrust.policyRootFingerprint)
        #expect(lastKnownGood.baselineRevision == 41)
        #expect(lastKnownGood.effectiveRevision == 7)
        let signedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(fixture.envelope)
        #expect(lastKnownGood.authenticatedEnvelopeBytes.starts(with: signedBytes))
        #expect(lastKnownGood.authenticatedEnvelopeBytes.count > signedBytes.count)
        #expect(lastKnownGood.canonicalPayloadBytes == (try EffectivePolicyProtocolV2.canonicalPayloadBytes(fixture.envelope.payload)))
        #expect(lastKnownGood.payload == fixture.envelope.payload)
    }

    @Test("diagnostics reports only the effective revision of a valid published policy")
    func diagnosticsReadsEffectiveRevision() async throws {
        let directory = try PolicyStoreDirectoryFixture()
        let store = directory.store()
        let fixture = try signedFixture(baselineRevision: 41, effectiveRevision: 7)
        let trustOnly = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: fixture.pinnedTrust)
        let lastKnownGood = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )

        #expect(store.appliedPolicyRevisionForDiagnostics() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        try await store.transaction { _ in .replace(trustOnly, ()) }
        #expect(store.appliedPolicyRevisionForDiagnostics() == nil)
        try await store.transaction { _ in .replace(lastKnownGood, ()) }
        #expect(directory.store().appliedPolicyRevisionForDiagnostics() == 7)
        try Data([0]).write(to: directory.recordURL)
        #expect(store.appliedPolicyRevisionForDiagnostics() == nil)
    }

    @Test("a signed payload retains but ignores an unknown policy term while known terms enforce")
    func signedUnknownPolicyTermIsIgnored() throws {
        let fixture = try signedFixture()
        let candidate = try TolerantEffectivePolicyEnvelope.decode(
            try envelopeDataWithSignedUnknownTerm(fixture)
        )
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            candidate: candidate
        )
        let decoded = try VerifiedPolicyStateCodec.decode(
            VerifiedPolicyStateCodec.encode(state)
        )
        let lastKnownGood = try #require(decoded.lastKnownGood)
        let evaluator = try OfflinePolicyEvaluator(lastKnownGood: lastKnownGood)

        #expect(String(decoding: lastKnownGood.canonicalPayloadBytes, as: UTF8.self)
            .contains("\"futureSyntheticTerm\""))
        #expect(
            evaluator.evaluate(
                PolicyEvaluationInputV2(
                    formulae: [],
                    casks: [],
                    requestedFormulae: [],
                    requestedCasks: [],
                    containsLocalPathInstall: false
                )
            ) == .evaluated(
                PolicyEvaluationResultV2(
                    prohibitedFormulae: [],
                    prohibitedCasks: [],
                    missingRequiredFormulae: ["homebrew/core/git"],
                    missingRequiredCasks: [],
                    deniedFormulae: [],
                    deniedCasks: [],
                    localPathInstallDenied: false
                )
            )
        )
        #expect(
            evaluator.admission(
                for: PolicyPackageEvaluationInputV2(
                    kind: .cask,
                    identity: "homebrew/cask/chrome",
                    isLocalPath: false
                )
            ) == .denied
        )
    }

    @Test("authenticated envelope identity includes the exact canonical signature set")
    func authenticatedEnvelopeIncludesSignatures() throws {
        let fixture = try signedFixture()
        let first = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )
        var alternateEnvelope = fixture.envelope
        let signedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(alternateEnvelope)
        var alternateSignature = alternateEnvelope.signatures[0].signature
        for _ in 0..<16 where alternateSignature == alternateEnvelope.signatures[0].signature {
            alternateSignature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                    try fixture.privateKey.signature(for: signedBytes).rawRepresentation
                )
            )
        }
        #expect(alternateSignature != alternateEnvelope.signatures[0].signature)
        alternateEnvelope.signatures[0].signature = alternateSignature
        let second = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: alternateEnvelope
        )

        #expect(first.lastKnownGood?.authenticatedEnvelopeBytes != second.lastKnownGood?.authenticatedEnvelopeBytes)
        #expect(first.lastKnownGood?.authenticatedEnvelopeDigest != second.lastKnownGood?.authenticatedEnvelopeDigest)
        #expect(first.lastKnownGood?.canonicalPayloadBytes == second.lastKnownGood?.canonicalPayloadBytes)
    }

    @Test("transition pins N plus one while retaining an N-signed last-known-good policy")
    func transitionRetainsOlderLastKnownGood() throws {
        let fixture = try signedFixture(epoch: 8)
        let accepted = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )
        let successorKey = P256.Signing.PrivateKey()
        let successorRoot = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            successorKey.publicKey.x963Representation
        )
        let successor = PolicyPinnedTrustV2(
            instanceId: fixture.pinnedTrust.instanceId,
            deviceId: fixture.pinnedTrust.deviceId,
            policyKeyEpoch: 9,
            policyRootPublicKey: successorRoot,
            policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(successorRoot)
        )

        let transitioned = try VerifiedPolicyStateCodec.transition(accepted, to: successor)
        let decoded = try VerifiedPolicyStateCodec.decode(VerifiedPolicyStateCodec.encode(transitioned))

        #expect(decoded.pinnedTrust == successor)
        #expect(decoded.lastKnownGood?.cachedPolicySigningEpoch == 8)
        #expect(decoded.lastKnownGood?.verificationIdentity.rootPublicKey == fixture.pinnedTrust.policyRootPublicKey)
        #expect(decoded.lastKnownGood?.verificationIdentity.rootFingerprint == fixture.pinnedTrust.policyRootFingerprint)
        #expect(decoded.lastKnownGood?.payload == fixture.envelope.payload)
    }

    @Test("state construction rejects inconsistent pinned trust and unverified policy")
    func constructionIsValidated() throws {
        let fixture = try signedFixture()
        var invalidPinned = fixture.pinnedTrust
        invalidPinned.policyRootFingerprint = String(repeating: "A", count: 43)
        #expect(throws: (any Error).self) {
            try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: invalidPinned)
        }

        var substituted = fixture.envelope
        substituted.deviceId = "22222222-2222-4222-8222-222222222222"
        #expect(throws: (any Error).self) {
            try VerifiedPolicyStateCodec.makeLastKnownGood(
                pinnedTrust: fixture.pinnedTrust,
                envelope: substituted
            )
        }
    }

    @Test("decode rejects malformed, incomplete, trailing, duplicate, unknown, and noncanonical records")
    func rejectsMalformedRecordShapes() throws {
        let fixture = try signedFixture()
        let state = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: fixture.pinnedTrust)
        let canonical = try VerifiedPolicyStateCodec.encode(state)
        let fields = try encodedFields(canonical)

        var malformedUTF8 = canonical
        malformedUTF8[fields[0].value.lowerBound] = 0xFF
        var duplicate = canonical
        duplicate[fields[1].record.lowerBound] = duplicate[fields[0].record.lowerBound]
        var unknown = canonical
        unknown[fields[0].record.lowerBound] = 0x7F
        var trailing = canonical
        trailing.append(0)
        var reordered = Data(canonical.prefix(fields[0].record.lowerBound))
        reordered.append(canonical[fields[1].record])
        reordered.append(canonical[fields[0].record])
        reordered.append(canonical[fields[1].record.upperBound...])

        for candidate in [malformedUTF8, Data(canonical.dropLast()), trailing, duplicate, unknown, reordered] {
            #expect(throws: (any Error).self) {
                try VerifiedPolicyStateCodec.decode(candidate)
            }
        }
    }

    @Test("decode recomputes digests and binds signed-frame fields to the record")
    func rejectsInternalInconsistency() throws {
        let fixture = try signedFixture(baselineRevision: 11, effectiveRevision: 12)
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )
        let canonical = try VerifiedPolicyStateCodec.encode(state)
        let fields = try encodedFields(canonical)

        var digestMismatch = canonical
        let digest = try #require(fields.first { $0.tag == 10 })
        digestMismatch[digest.value.lowerBound] = digestMismatch[digest.value.lowerBound] == 0x41 ? 0x42 : 0x41

        var coordinateMismatch = canonical
        let baseline = try #require(fields.first { $0.tag == 7 })
        coordinateMismatch[baseline.value.upperBound - 1] ^= 1

        #expect(throws: (any Error).self) { try VerifiedPolicyStateCodec.decode(digestMismatch) }
        #expect(throws: (any Error).self) { try VerifiedPolicyStateCodec.decode(coordinateMismatch) }
    }

    @Test("decode rejects a noncanonical signature set even when its digest is consistent")
    func rejectsNoncanonicalAuthenticatedEnvelope() throws {
        let fixture = try signedFixture()
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )
        var candidate = try VerifiedPolicyStateCodec.encode(state)
        let authenticatedField = try #require(
            try encodedFields(candidate).first { $0.tag == 9 }
        )
        var authenticatedBytes = Data(candidate[authenticatedField.value])
        authenticatedBytes.insert(0x20, at: authenticatedBytes.index(before: authenticatedBytes.endIndex))
        candidate = try replacingField(9, in: candidate, with: authenticatedBytes)
        let digest = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: authenticatedBytes))
        )
        candidate = try replacingField(10, in: candidate, with: Data(digest.utf8))

        #expect(throws: (any Error).self) {
            try VerifiedPolicyStateCodec.decode(candidate)
        }
    }

    @Test("decode rejects a forged canonical envelope even with recomputed digests")
    func rejectsForgedCanonicalAuthenticatedEnvelope() throws {
        let fixture = try signedFixture()
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )
        var candidate = try VerifiedPolicyStateCodec.encode(state)
        let signedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(fixture.envelope)
        let rogueKey = P256.Signing.PrivateKey()
        let rogueSignature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                try rogueKey.signature(for: signedBytes).rawRepresentation
            )
        )
        var authenticatedBytes = signedBytes
        authenticatedBytes.append(
            Data("[{\"epoch\":\(fixture.envelope.signingKeyEpoch),\"signature\":\"\(rogueSignature)\"}]".utf8)
        )
        candidate = try replacingField(9, in: candidate, with: authenticatedBytes)
        let forgedDigest = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: authenticatedBytes))
        )
        candidate = try replacingField(10, in: candidate, with: Data(forgedDigest.utf8))

        #expect(throws: (any Error).self) {
            try VerifiedPolicyStateCodec.decode(candidate)
        }
    }

    @Test("a retained older LKG blocks another root transition until policy refresh")
    func retainedLastKnownGoodBlocksSecondTransition() throws {
        let fixture = try signedFixture(epoch: 8)
        let accepted = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )
        let successor = try successorTrust(after: fixture.pinnedTrust)
        let transitioned = try VerifiedPolicyStateCodec.transition(accepted, to: successor)
        let secondSuccessor = try successorTrust(after: successor)

        #expect(throws: (any Error).self) {
            try VerifiedPolicyStateCodec.transition(transitioned, to: secondSuccessor)
        }
    }

    @Test("an active-root bundle refresh permits the next root transition")
    func activeBundleRefreshPermitsNextTransition() throws {
        let fixture = try signedFixture(epoch: 8)
        let accepted = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )
        let successorKey = P256.Signing.PrivateKey()
        let successorRoot = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            successorKey.publicKey.x963Representation
        )
        let successor = PolicyPinnedTrustV2(
            instanceId: fixture.pinnedTrust.instanceId,
            deviceId: fixture.pinnedTrust.deviceId,
            policyKeyEpoch: 9,
            policyRootPublicKey: successorRoot,
            policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(successorRoot)
        )
        _ = try VerifiedPolicyStateCodec.transition(accepted, to: successor)
        let refreshedFixture = try signedFixture(
            epoch: 9,
            baselineRevision: 4,
            effectiveRevision: 10,
            privateKey: successorKey,
            instanceId: successor.instanceId,
            deviceId: successor.deviceId
        )
        let refreshed = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: successor,
            envelope: refreshedFixture.envelope
        )
        let secondSuccessor = try successorTrust(after: successor)

        let transitionedAgain = try VerifiedPolicyStateCodec.transition(
            refreshed,
            to: secondSuccessor
        )
        #expect(transitionedAgain.pinnedTrust == secondSuccessor)
        #expect(transitionedAgain.lastKnownGood?.verificationIdentity.signingKeyEpoch == 9)
    }

    @Test("decode rejects active epoch bumps that retain the cached root or skip an epoch")
    func rejectsInvalidCachedToActiveRootRelationships() throws {
        let fixture = try signedFixture(epoch: 8)
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: fixture.pinnedTrust,
            envelope: fixture.envelope
        )
        let canonical = try VerifiedPolicyStateCodec.encode(state)
        let sameRootSuccessor = try replacingField(
            3,
            in: canonical,
            with: encodedUInt64(9)
        )
        let skippedEpoch = try replacingField(
            3,
            in: canonical,
            with: encodedUInt64(10)
        )

        #expect(throws: (any Error).self) {
            try VerifiedPolicyStateCodec.decode(sameRootSuccessor)
        }
        #expect(throws: (any Error).self) {
            try VerifiedPolicyStateCodec.decode(skippedEpoch)
        }
    }
}

private struct SignedPolicyFixture {
    let privateKey: P256.Signing.PrivateKey
    let pinnedTrust: PolicyPinnedTrustV2
    let envelope: EffectivePolicyEnvelopeV2
}

private func signedFixture(
    epoch: UInt64 = 4,
    baselineRevision: UInt64 = 3,
    effectiveRevision: UInt64 = 9,
    privateKey: P256.Signing.PrivateKey? = nil,
    instanceId: String = "11111111-1111-4111-8111-111111111111",
    deviceId: String = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
) throws -> SignedPolicyFixture {
    let key = privateKey ?? P256.Signing.PrivateKey()
    let root = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
    let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(root)
    let payload = EffectivePolicyPayloadV2(
        formulae: EffectivePolicyRulesV2(
            admission: .open,
            allowed: [],
            required: ["homebrew/core/git"],
            prohibited: []
        ),
        casks: EffectivePolicyRulesV2(
            admission: .allowlist,
            allowed: ["homebrew/cask/firefox"],
            required: [],
            prohibited: []
        )
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    let payloadDigest = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: payloadBytes))
    )
    let placeholder = try key.signature(for: Data()).rawRepresentation
    let normalizedPlaceholder = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(placeholder)
    )
    var envelope = EffectivePolicyEnvelopeV2(
        instanceId: instanceId,
        deviceId: deviceId,
        baselineRevision: baselineRevision,
        effectiveRevision: effectiveRevision,
        signingKeyEpoch: epoch,
        issuedAt: 1_785_751_200,
        payload: payload,
        canonicalPayloadSha256: payloadDigest,
        canonicalPayloadLength: UInt64(payloadBytes.count),
        signatures: [
            EffectivePolicySignatureV2(
                epoch: epoch,
                signature: normalizedPlaceholder
            )
        ]
    )
    let signature = try key.signature(for: EffectivePolicyProtocolV2.buildSignedBytes(envelope))
    let normalizedSignature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(signature.rawRepresentation)
    )
    envelope.signatures = [
        EffectivePolicySignatureV2(
            epoch: epoch,
            signature: normalizedSignature
        )
    ]
    return SignedPolicyFixture(
        privateKey: key,
        pinnedTrust: PolicyPinnedTrustV2(
            instanceId: envelope.instanceId,
            deviceId: envelope.deviceId,
            policyKeyEpoch: epoch,
            policyRootPublicKey: root,
            policyRootFingerprint: fingerprint
        ),
        envelope: envelope
    )
}

private func envelopeDataWithSignedUnknownTerm(
    _ fixture: SignedPolicyFixture
) throws -> Data {
    let knownBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(fixture.envelope.payload)
    var payload = try #require(
        JSONSerialization.jsonObject(with: knownBytes) as? [String: Any]
    )
    payload["futureSyntheticTerm"] = ["ignored-by-this-endpoint"]
    let canonicalPayload = try JSONSerialization.data(
        withJSONObject: payload,
        options: [.sortedKeys, .withoutEscapingSlashes]
    )
    let digest = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: canonicalPayload))
    )
    var object: [String: Any] = [
        "schemaId": fixture.envelope.schemaId,
        "protocolVersion": fixture.envelope.protocolVersion,
        "instanceId": fixture.envelope.instanceId,
        "deviceId": fixture.envelope.deviceId,
        "baselineRevision": fixture.envelope.baselineRevision,
        "effectiveRevision": fixture.envelope.effectiveRevision,
        "signingKeyEpoch": fixture.envelope.signingKeyEpoch,
        "issuedAt": fixture.envelope.issuedAt,
        "payload": payload,
        "canonicalPayloadSha256": digest,
        "canonicalPayloadLength": canonicalPayload.count,
        "signatures": fixture.envelope.signatures.map {
            ["epoch": $0.epoch, "signature": $0.signature]
        },
    ]
    let unsigned = try JSONSerialization.data(
        withJSONObject: object,
        options: [.sortedKeys, .withoutEscapingSlashes]
    )
    let candidate = try TolerantEffectivePolicyEnvelope.decode(unsigned)
    let rawSignature = try fixture.privateKey.signature(for: candidate.signedBytes).rawRepresentation
    let signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(rawSignature)
    )
    object["signatures"] = [[
        "epoch": fixture.envelope.signingKeyEpoch,
        "signature": signature,
    ]]
    return try JSONSerialization.data(
        withJSONObject: object,
        options: [.sortedKeys, .withoutEscapingSlashes]
    )
}

private struct EncodedField {
    let tag: UInt8
    let record: Range<Data.Index>
    let value: Range<Data.Index>
}

private func encodedFields(_ data: Data) throws -> [EncodedField] {
    var offset = 10
    var fields: [EncodedField] = []
    let count = Int(data[9])
    for _ in 0..<count {
        let start = offset
        let tag = data[offset]
        let length = data[(offset + 1)..<(offset + 5)].reduce(0) { ($0 << 8) | Int($1) }
        let valueStart = offset + 5
        let end = valueStart + length
        guard end <= data.count else { throw FixtureError.invalidEncoding }
        fields.append(EncodedField(tag: tag, record: start..<end, value: valueStart..<end))
        offset = end
    }
    return fields
}

private func replacingField(_ tag: UInt8, in data: Data, with value: Data) throws -> Data {
    let target = try #require(try encodedFields(data).first { $0.tag == tag })
    var result = data
    result.replaceSubrange(target.value, with: value)
    let length = UInt32(value.count)
    let lengthOffset = target.record.lowerBound + 1
    result[lengthOffset] = UInt8((length >> 24) & 0xFF)
    result[lengthOffset + 1] = UInt8((length >> 16) & 0xFF)
    result[lengthOffset + 2] = UInt8((length >> 8) & 0xFF)
    result[lengthOffset + 3] = UInt8(length & 0xFF)
    return result
}

private func encodedUInt64(_ value: UInt64) -> Data {
    Data(stride(from: 56, through: 0, by: -8).map {
        UInt8((value >> UInt64($0)) & 0xFF)
    })
}

private enum FixtureError: Error {
    case invalidEncoding
}

private func successorTrust(after previous: PolicyPinnedTrustV2) throws -> PolicyPinnedTrustV2 {
    let key = P256.Signing.PrivateKey()
    let root = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
    return PolicyPinnedTrustV2(
        instanceId: previous.instanceId,
        deviceId: previous.deviceId,
        policyKeyEpoch: previous.policyKeyEpoch + 1,
        policyRootPublicKey: root,
        policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(root)
    )
}
