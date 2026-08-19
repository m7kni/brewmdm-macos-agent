import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing
@testable import BrewMDMDeviceIdentity

@Test("proof builder consumes both shared protocol vector envelopes")
func proofBuilderConsumesBothSharedProtocolVectorEnvelopes() async throws {
    let key = VectorSigningKey()
    let builder = DeviceIdentityProofBuilder(signingKey: key)

    for vector in DeviceAuthenticationVector.all {
        let proof = try await builder.makeProof(envelope: vector.envelope)

        #expect(proof.publicKey == DeviceAuthenticationVector.publicKey)
        #expect(proof.signature == vector.signature)
        #expect(proof.publicKey.utf8.count == 87)
        #expect(proof.signature.utf8.count == 86)
        #expect(!proof.publicKey.contains("="))
        #expect(!proof.signature.contains("="))
        #expect(
            try DeviceAuthenticationProtocolV2.validateP1363Signature(proof.signature).count
                == DeviceAuthenticationV2Limits.signatureBytes
        )
        #expect(
            try DeviceAuthenticationProtocolV2.verifySignature(
                publicKey: proof.publicKey,
                signature: proof.signature,
                envelope: vector.envelope
            )
        )
    }
}

@Test("proof builder consumes all four lifecycle protocol vector envelopes")
func proofBuilderConsumesAllLifecycleProtocolVectorEnvelopes() async throws {
    for vector in DeviceLifecycleVector.all {
        let key = LifecycleVectorSigningKey(
            publicKey: vector.signingPublicKey,
            vector: vector
        )
        let proof = try await DeviceIdentityProofBuilder(signingKey: key).makeProof(
            envelope: vector.envelope
        )

        #expect(proof.publicKey == vector.signingPublicKey)
        #expect(proof.signature == vector.signature)
        #expect(proof.publicKey.utf8.count == 87)
        #expect(proof.signature.utf8.count == 86)
        #expect(!proof.publicKey.contains("="))
        #expect(!proof.signature.contains("="))
        #expect(
            try DeviceAuthenticationProtocolV2.validateP1363Signature(proof.signature).count
                == DeviceAuthenticationV2Limits.signatureBytes
        )
        #expect(
            try DeviceLifecycleProtocolV1.verifySignature(
                publicKey: proof.publicKey,
                signature: proof.signature,
                envelope: vector.envelope
            )
        )
    }
}

@Test("proof builder normalizes a genuine high-S signature before transmission")
func proofBuilderNormalizesGenuineHighSSignature() async throws {
    let vector = DeviceAuthenticationVector.all[0]
    let highSignature =
        "kxG4oPi4phkLPPVGB5HN1d1YIlkqPn72m8EWuS274YO"
        + "5svbzXl-vwdG88cmZRCYoIrP5hOtW7zgz1F9gHMJBqA"
    let key = FixedVectorSigningKey(signature: highSignature)

    #expect(
        try DeviceAuthenticationProtocolV2.normalizeP1363Signature(highSignature)
            == vector.signature
    )

    let proof = try await DeviceIdentityProofBuilder(signingKey: key).makeProof(
        envelope: vector.envelope
    )

    #expect(proof.signature == vector.signature)
    #expect(
        try DeviceAuthenticationProtocolV2.verifySignature(
            publicKey: proof.publicKey,
            signature: proof.signature,
            envelope: vector.envelope
        )
    )
}

@Test("proof signature cannot be substituted across instances")
func proofSignatureCannotBeSubstitutedAcrossInstances() async throws {
    let vector = DeviceAuthenticationVector.all[0]
    let proof = try await DeviceIdentityProofBuilder(signingKey: VectorSigningKey()).makeProof(
        envelope: vector.envelope
    )
    var substituted = vector.envelope
    substituted.instanceId = "10213243-5465-7687-98a9-bacbdcedfe0f"

    #expect(
        try !DeviceAuthenticationProtocolV2.verifySignature(
            publicKey: proof.publicKey,
            signature: proof.signature,
            envelope: substituted
        )
    )
}

@Test("proof failures collapse signer details to fixed secret-free errors")
func proofFailuresAreFixedAndSecretFree() async {
    let secret = "claim-session-or-key-material-must-not-escape"
    let key = LeakingProofSigningKey(secret: secret)

    do {
        _ = try await DeviceIdentityProofBuilder(signingKey: key).makeProof(
            envelope: DeviceAuthenticationVector.all[0].envelope
        )
        Issue.record("expected signing to fail")
    } catch {
        #expect(error as? DeviceIdentityError == .signingFailed)
        #expect(!String(describing: error).contains(secret))
        #expect(!String(reflecting: error).contains(secret))
    }
}

@Test("enrollment commitment proofs use only the enrollment commitment purpose")
func enrollmentCommitmentProofsUseEnrollmentCommitmentPurpose() async throws {
    let key = PurposeRecordingSigningKey()
    let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(repeating: 0, count: 32)
    )
    let envelope = DeviceEnrollmentCommitmentSignedEnvelopeV1(
        instanceId: "00112233-4455-6677-8899-aabbccddeeff",
        challenge: digest,
        challengeId: "11223344-5566-7788-99aa-bbccddeeff00",
        deviceId: "10213243-5465-7687-98a9-bacbdcedfe0f",
        keyId: "ffeeddcc-bbaa-9988-7766-554433221100",
        deviceAuthorityVersion: 1,
        expectedPolicyKeyEpoch: 1,
        platform: "macos",
        homebrewPrefix: "/opt/homebrew",
        issuedAt: 1_785_751_200,
        expiresAt: 1_785_751_500,
        bodyDigest: digest
    )

    _ = try await DeviceIdentityProofBuilder(signingKey: key).makeProof(envelope: envelope)

    #expect(key.purposes == [.deviceEnrollmentCommitmentV1])
}

private final class VectorSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper

    func publicKeyX963() async throws -> Data {
        try decodeBase64URL(DeviceAuthenticationVector.publicKey)
    }

    func sign(
        _ message: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        guard purpose == .deviceAuthenticationV2,
              let vector = DeviceAuthenticationVector.all.first(where: {
            $0.signedBytesHex == message.hex
        }) else {
            throw VectorError.unexpectedSignedBytes
        }
        return try decodeBase64URL(vector.signature)
    }
}

private final class LifecycleVectorSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let publicKey: String
    private let vector: DeviceLifecycleVector

    init(publicKey: String, vector: DeviceLifecycleVector) {
        self.publicKey = publicKey
        self.vector = vector
    }

    func publicKeyX963() async throws -> Data {
        try decodeBase64URL(publicKey)
    }

    func sign(
        _ message: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        guard purpose == .deviceLifecycleV1,
              message.hex == vector.signedBytesHex
        else {
            throw VectorError.unexpectedSignedBytes
        }
        return try decodeBase64URL(vector.signature)
    }
}

private final class FixedVectorSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let signature: String

    init(signature: String) {
        self.signature = signature
    }

    func publicKeyX963() async throws -> Data {
        try decodeBase64URL(DeviceAuthenticationVector.publicKey)
    }

    func sign(
        _: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        guard purpose == .deviceAuthenticationV2 else {
            throw VectorError.unexpectedSignedBytes
        }
        return try decodeBase64URL(signature)
    }
}

private final class LeakingProofSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let secret: String

    init(secret: String) {
        self.secret = secret
    }

    func publicKeyX963() async throws -> Data {
        try decodeBase64URL(DeviceAuthenticationVector.publicKey)
    }

    func sign(
        _: Data,
        purpose _: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        throw LeakingProofError.details(secret)
    }
}

private final class PurposeRecordingSigningKey: DeviceIdentitySigningKey,
    @unchecked Sendable
{
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()
    private(set) var purposes = [DeviceIdentitySigningPurpose]()

    func publicKeyX963() async throws -> Data {
        key.publicKey.x963Representation
    }

    func sign(
        _ message: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        purposes.append(purpose)
        return try key.signature(for: message).rawRepresentation
    }
}

private struct DeviceAuthenticationVector {
    static let publicKey =
        "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKW"
        + "T-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU"

    let envelope: DeviceAuthenticationSignedEnvelopeV2
    let signedBytesHex: String
    let signature: String

    static let all = [
        DeviceAuthenticationVector(
            envelope: .init(
                instanceId: "00112233-4455-6677-8899-aabbccddeeff",
                proofKind: .enrollmentKeyPossession,
                challenge: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                challengeId: "11223344-5566-7788-99aa-bbccddeeff00",
                deviceId: "10213243-5465-7687-98a9-bacbdcedfe0f",
                keyId: "ffeeddcc-bbaa-9988-7766-554433221100",
                method: "POST",
                registeredRoute: "/agent/v1/enrollment/complete",
                issuedAt: 1_785_753_600,
                expiresAt: 1_785_753_900,
                bodyDigest: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8"
            ),
            signedBytesHex:
                "001d627265776d646d2e6465766963652d61757468656e7469636174696f6e"
                + "000102001000112233445566778899aabbccddeeff"
                + "0019656e726f6c6c6d656e742d6b65792d706f7373657373696f6e"
                + "0020000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
                + "0010112233445566778899aabbccddeeff00"
                + "0010102132435465768798a9bacbdcedfe0f"
                + "0010ffeeddccbbaa998877665544332211000004504f5354"
                + "001d2f6167656e742f76312f656e726f6c6c6d656e742f636f6d706c657465"
                + "0008000000006a7070000008000000006a70712c"
                + "0020202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f",
            signature:
                "kxG4oPi4phkLPPVGB5HN1d1YIlkqPn72m8EWuS274YN"
                + "GTQkLoaBQPy5DDjZmu9nXmjMBKLvAr0y_5Wti36DjqQ"
        ),
        DeviceAuthenticationVector(
            envelope: .init(
                instanceId: "00112233-4455-6677-8899-aabbccddeeff",
                proofKind: .deviceSession,
                challenge: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                challengeId: "11223344-5566-7788-99aa-bbccddeeff00",
                deviceId: "10213243-5465-7687-98a9-bacbdcedfe0f",
                keyId: "ffeeddcc-bbaa-9988-7766-554433221100",
                method: "POST",
                registeredRoute: "/agent/v1/authentication/session",
                issuedAt: 1_785_753_600,
                expiresAt: 1_785_753_900,
                bodyDigest: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8"
            ),
            signedBytesHex:
                "001d627265776d646d2e6465766963652d61757468656e7469636174696f6e"
                + "000102001000112233445566778899aabbccddeeff"
                + "000e6465766963652d73657373696f6e"
                + "0020000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
                + "0010112233445566778899aabbccddeeff00"
                + "0010102132435465768798a9bacbdcedfe0f"
                + "0010ffeeddccbbaa998877665544332211000004504f5354"
                + "00202f6167656e742f76312f61757468656e7469636174696f6e2f73657373696f6e"
                + "0008000000006a7070000008000000006a70712c"
                + "0020202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f",
            signature:
                "qkqiruTxhneNJDglYNHqam-1tiy6zlwFaYqlLM5M7VE"
                + "QKLa8bh3JHq1WcmOQO9tT5K3dQiRcm8JqToB3jFOC7g"
        ),
    ]
}

private struct DeviceLifecycleVector {
    static let currentPublicKey =
        "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKW"
        + "T-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU"
    static let proposedPublicKey =
        "BHzyexiNA09-ilI4AwS1GsPAiWnid_IbNaYLSPxHZpl4"
        + "B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E"

    let envelope: DeviceLifecycleSignedEnvelopeV1
    let signedBytesHex: String
    let signature: String
    let signingPublicKey: String

    static let all = [
        DeviceLifecycleVector(
            envelope: .init(
                proofKind: .deviceKeyRotationAuthorize,
                challenge: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                challengeId: "00112233-4455-6677-8899-aabbccddeeff",
                operationId: "11111111-2222-3333-4444-555555555555",
                deviceId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                currentKeyId: "12345678-1234-5678-9abc-def012345678",
                newKeyId: "87654321-4321-8765-cba9-876543210fed",
                expectedAuthorityVersion: 7,
                expectedGeneration: 3,
                proposedKeyFingerprint: "qfMA61lg6JEzr3NiARoeJvDi6i423EAqBK9sGSuJGow",
                method: "POST",
                registeredRoute: "/agent/v1/device-key-rotation/complete",
                issuedAt: 1_785_753_600,
                expiresAt: 1_785_753_900,
                bodyDigest: "y8yvQ6PvTNW7es_RwXG4nKAVgRXyLBPEBH_LNVb02-c"
            ),
            signedBytesHex:
                "0018627265776d646d2e6465766963652d6c6966656379636c65000101001d646576696365"
                + "2d6b65792d726f746174696f6e2d617574686f72697a650020000102030405060708090a0b"
                + "0c0d0e0f101112131415161718191a1b1c1d1e1f001000112233445566778899aabbccddeeff"
                + "0010111111112222333344445555555555550010aaaaaaaabbbbccccddddeeeeeeeeeeee0010"
                + "12345678123456789abcdef01234567800108765432143218765cba9876543210fed00080000"
                + "000000000007000800000000000000030020a9f300eb5960e89133af7362011a1e26f0e2ea"
                + "2e36dc402a04af6c192b891a8c0004504f535400262f6167656e742f76312f646576696365"
                + "2d6b65792d726f746174696f6e2f636f6d706c6574650008000000006a7070000008000000"
                + "006a70712c0020cbccaf43a3ef4cd5bb7acfd1c171b89ca0158115f22c13c4047fcb3556f4dbe7",
            signature:
                "bpmql96idjHSbThPAFL1_PevVuBKsWM4DkAVQFKG4Sg"
                + "NOpjWSTi3zR7X2vDWsi-fMl3abjTiXtDiP1HUCt9B6Q",
            signingPublicKey: currentPublicKey
        ),
        DeviceLifecycleVector(
            envelope: .init(
                proofKind: .deviceKeyRotationPossession,
                challenge: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8",
                challengeId: "10213243-5465-7687-98a9-bacbdcedfe0f",
                operationId: "11111111-2222-3333-4444-555555555555",
                deviceId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                currentKeyId: "12345678-1234-5678-9abc-def012345678",
                newKeyId: "87654321-4321-8765-cba9-876543210fed",
                expectedAuthorityVersion: 7,
                expectedGeneration: 3,
                proposedKeyFingerprint: "qfMA61lg6JEzr3NiARoeJvDi6i423EAqBK9sGSuJGow",
                method: "POST",
                registeredRoute: "/agent/v1/device-key-rotation/complete",
                issuedAt: 1_785_753_600,
                expiresAt: 1_785_753_900,
                bodyDigest: "y8yvQ6PvTNW7es_RwXG4nKAVgRXyLBPEBH_LNVb02-c"
            ),
            signedBytesHex:
                "0018627265776d646d2e6465766963652d6c6966656379636c65000101001e646576696365"
                + "2d6b65792d726f746174696f6e2d706f7373657373696f6e0020202122232425262728292a"
                + "2b2c2d2e2f303132333435363738393a3b3c3d3e3f0010102132435465768798a9bacbdcedfe0f"
                + "0010111111112222333344445555555555550010aaaaaaaabbbbccccddddeeeeeeeeeeee0010"
                + "12345678123456789abcdef01234567800108765432143218765cba9876543210fed00080000"
                + "000000000007000800000000000000030020a9f300eb5960e89133af7362011a1e26f0e2ea"
                + "2e36dc402a04af6c192b891a8c0004504f535400262f6167656e742f76312f646576696365"
                + "2d6b65792d726f746174696f6e2f636f6d706c6574650008000000006a7070000008000000"
                + "006a70712c0020cbccaf43a3ef4cd5bb7acfd1c171b89ca0158115f22c13c4047fcb3556f4dbe7",
            signature:
                "f7yoI8PWeLOfUw5mhxRcG2mddf6C_aw-1SoUi27qiV"
                + "oaEqUDTnQ8vdOsi6yyL8leZ20waQPELuC0B2QE32rXCQ",
            signingPublicKey: proposedPublicKey
        ),
        DeviceLifecycleVector(
            envelope: .init(
                proofKind: .deviceReEnrollmentPossession,
                challenge: "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8",
                challengeId: "20314253-6475-8697-a8b9-cadbecfd0e1f",
                operationId: "66666666-7777-8888-9999-aaaaaaaaaaaa",
                deviceId: "00000000-0000-0000-0000-000000000000",
                currentKeyId: "00000000-0000-0000-0000-000000000000",
                newKeyId: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff",
                expectedAuthorityVersion: 0,
                expectedGeneration: 0,
                proposedKeyFingerprint: "qfMA61lg6JEzr3NiARoeJvDi6i423EAqBK9sGSuJGow",
                method: "POST",
                registeredRoute: "/agent/v1/re-enrollment/complete",
                issuedAt: 1_785_753_600,
                expiresAt: 1_785_753_900,
                bodyDigest: "OBch_QY2ZJZhjvhPzwgaL70q6ustNlmjEkJIazOeCDo"
            ),
            signedBytesHex:
                "0018627265776d646d2e6465766963652d6c6966656379636c65000101001f646576696365"
                + "2d72652d656e726f6c6c6d656e742d706f7373657373696f6e002040414243444546474849"
                + "4a4b4c4d4e4f505152535455565758595a5b5c5d5e5f00102031425364758697a8b9cadbecfd0e1f"
                + "001066666666777788889999aaaaaaaaaaaa0010000000000000000000000000000000000010"
                + "000000000000000000000000000000000010bbbbbbbbccccddddeeeeffffffffffff00080000"
                + "000000000000000800000000000000000020a9f300eb5960e89133af7362011a1e26f0e2ea"
                + "2e36dc402a04af6c192b891a8c0004504f535400202f6167656e742f76312f72652d656e726f"
                + "6c6c6d656e742f636f6d706c6574650008000000006a7070000008000000006a70712c0020"
                + "381721fd06366496618ef84fcf081a2fbd2aeaeb2d3659a31242486b339e083a",
            signature:
                "wVapl3wgzgwTTHChedhPyJlZS6-dMv_xxDfnCO1iVy"
                + "5csFRDN1OuKP5cb-II-EvNGCbsgfpwDQ9UO5omdmxu1g",
            signingPublicKey: proposedPublicKey
        ),
        DeviceLifecycleVector(
            envelope: .init(
                proofKind: .deviceReEnrollmentCompletion,
                challenge: "YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8",
                challengeId: "30415263-7485-96a7-b8c9-daebfc0d1e2f",
                operationId: "66666666-7777-8888-9999-aaaaaaaaaaaa",
                deviceId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                currentKeyId: "12345678-1234-5678-9abc-def012345678",
                newKeyId: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff",
                expectedAuthorityVersion: 9,
                expectedGeneration: 4,
                proposedKeyFingerprint: "qfMA61lg6JEzr3NiARoeJvDi6i423EAqBK9sGSuJGow",
                method: "POST",
                registeredRoute: "/agent/v1/re-enrollment/complete",
                issuedAt: 1_785_753_600,
                expiresAt: 1_785_753_900,
                bodyDigest: "OBch_QY2ZJZhjvhPzwgaL70q6ustNlmjEkJIazOeCDo"
            ),
            signedBytesHex:
                "0018627265776d646d2e6465766963652d6c6966656379636c65000101001f646576696365"
                + "2d72652d656e726f6c6c6d656e742d636f6d706c6574696f6e002060616263646566676869"
                + "6a6b6c6d6e6f707172737475767778797a7b7c7d7e7f001030415263748596a7b8c9daebfc0d1e2f"
                + "001066666666777788889999aaaaaaaaaaaa0010aaaaaaaabbbbccccddddeeeeeeeeeeee0010"
                + "12345678123456789abcdef0123456780010bbbbbbbbccccddddeeeeffffffffffff00080000"
                + "000000000009000800000000000000040020a9f300eb5960e89133af7362011a1e26f0e2ea"
                + "2e36dc402a04af6c192b891a8c0004504f535400202f6167656e742f76312f72652d656e726f"
                + "6c6c6d656e742f636f6d706c6574650008000000006a7070000008000000006a70712c0020"
                + "381721fd06366496618ef84fcf081a2fbd2aeaeb2d3659a31242486b339e083a",
            signature:
                "GX4TLSEiYx8f8RtNyj_BG921Se34pXAGZfSHCoNTv3"
                + "Yv_6-8YIQ_gPi-V3WHLokjKhjCGbJoeRbufpEaM_lcTg",
            signingPublicKey: proposedPublicKey
        ),
    ]
}

private func decodeBase64URL(_ value: String) throws -> Data {
    let translated = value
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
        + String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
    guard let data = Data(base64Encoded: translated) else {
        throw VectorError.invalidBase64URL
    }
    return data
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

private enum VectorError: Error {
    case invalidBase64URL
    case unexpectedSignedBytes
}

private enum LeakingProofError: Error {
    case details(String)
}
