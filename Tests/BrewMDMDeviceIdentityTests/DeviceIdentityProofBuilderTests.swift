import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMDeviceIdentity

@Test("proof builder consumes both shared protocol vector envelopes")
func proofBuilderConsumesBothSharedProtocolVectorEnvelopes() throws {
    let key = VectorSigningKey()
    let builder = DeviceIdentityProofBuilder(signingKey: key)

    for vector in DeviceAuthenticationVector.all {
        let proof = try builder.makeProof(envelope: vector.envelope)

        #expect(proof.publicKey == DeviceAuthenticationVector.publicKey)
        #expect(proof.signature == vector.signature)
        #expect(proof.publicKey.utf8.count == 87)
        #expect(proof.signature.utf8.count == 86)
        #expect(!proof.publicKey.contains("="))
        #expect(!proof.signature.contains("="))
        #expect(try DeviceAuthenticationProtocolV1.validateP1363Signature(proof.signature).count == 64)
        #expect(
            try DeviceAuthenticationProtocolV1.verifySignature(
                publicKey: proof.publicKey,
                signature: proof.signature,
                envelope: vector.envelope
            )
        )
    }
}

@Test("proof builder normalizes a genuine high-S signature before transmission")
func proofBuilderNormalizesGenuineHighSSignature() throws {
    let vector = DeviceAuthenticationVector.all[1]
    let highSignature =
        "VR2mUo8IYDKk4TMEHvIgxEqI-CQukXsIrftWftQMQe_"
        + "FSV-yoMD3Yw5xQUpIHbQg8dxs0AI0vAsUD3PSiyXgfQ"
    let key = FixedVectorSigningKey(signature: highSignature)

    let proof = try DeviceIdentityProofBuilder(signingKey: key).makeProof(
        envelope: vector.envelope
    )

    #expect(proof.signature == vector.signature)
    #expect(
        try DeviceAuthenticationProtocolV1.verifySignature(
            publicKey: proof.publicKey,
            signature: proof.signature,
            envelope: vector.envelope
        )
    )
}

@Test("proof failures collapse signer details to fixed secret-free errors")
func proofFailuresAreFixedAndSecretFree() {
    let secret = "claim-session-or-key-material-must-not-escape"
    let key = LeakingProofSigningKey(secret: secret)

    do {
        _ = try DeviceIdentityProofBuilder(signingKey: key).makeProof(
            envelope: DeviceAuthenticationVector.all[0].envelope
        )
        Issue.record("expected signing to fail")
    } catch {
        #expect(error as? DeviceIdentityError == .signingFailed)
        #expect(!String(describing: error).contains(secret))
        #expect(!String(reflecting: error).contains(secret))
    }
}

private final class VectorSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.softwareKeychain

    func publicKeyX963() throws -> Data {
        try decodeBase64URL(DeviceAuthenticationVector.publicKey)
    }

    func sign(_ message: Data) throws -> Data {
        guard let vector = DeviceAuthenticationVector.all.first(where: {
            $0.signedBytesHex == message.hex
        }) else {
            throw VectorError.unexpectedSignedBytes
        }
        return try decodeBase64URL(vector.signature)
    }
}

private final class FixedVectorSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.softwareKeychain
    private let signature: String

    init(signature: String) {
        self.signature = signature
    }

    func publicKeyX963() throws -> Data {
        try decodeBase64URL(DeviceAuthenticationVector.publicKey)
    }

    func sign(_ message: Data) throws -> Data {
        try decodeBase64URL(signature)
    }
}

private final class LeakingProofSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.softwareKeychain
    private let secret: String

    init(secret: String) {
        self.secret = secret
    }

    func publicKeyX963() throws -> Data {
        try decodeBase64URL(DeviceAuthenticationVector.publicKey)
    }

    func sign(_ message: Data) throws -> Data {
        throw LeakingProofError.details(secret)
    }
}

private struct DeviceAuthenticationVector {
    static let publicKey =
        "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKW"
        + "T-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU"

    let envelope: DeviceAuthenticationSignedEnvelopeV1
    let signedBytesHex: String
    let signature: String

    static let all = [
        DeviceAuthenticationVector(
            envelope: .init(
                proofKind: .enrollmentKeyPossession,
                challenge: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                challengeId: "00112233-4455-6677-8899-aabbccddeeff",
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
                + "0001010019656e726f6c6c6d656e742d6b65792d706f7373657373696f6e"
                + "0020000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
                + "001000112233445566778899aabbccddeeff"
                + "0010102132435465768798a9bacbdcedfe0f"
                + "0010ffeeddccbbaa998877665544332211000004504f5354"
                + "001d2f6167656e742f76312f656e726f6c6c6d656e742f636f6d706c657465"
                + "0008000000006a7070000008000000006a70712c"
                + "0020202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f",
            signature:
                "HheLzEh965EYXdMvz9YPjw2CJLPOpry9yPrdIMamoLJ"
                + "B5aoo4i7CfYw28_U5OqEzr1qfzD-lezluUiZX9bmNRQ"
        ),
        DeviceAuthenticationVector(
            envelope: .init(
                proofKind: .deviceSession,
                challenge: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                challengeId: "00112233-4455-6677-8899-aabbccddeeff",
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
                + "000101000e6465766963652d73657373696f6e"
                + "0020000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
                + "001000112233445566778899aabbccddeeff"
                + "0010102132435465768798a9bacbdcedfe0f"
                + "0010ffeeddccbbaa998877665544332211000004504f5354"
                + "00202f6167656e742f76312f61757468656e7469636174696f6e2f73657373696f6e"
                + "0008000000006a7070000008000000006a70712c"
                + "0020202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f",
            signature:
                "VR2mUo8IYDKk4TMEHvIgxEqI-CQukXsIrftWftQMQe8"
                + "6tqBMXz8InfGOvrW34kveywqN3aTi4nnfqlbwcT1E1A"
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
