import BrewMDMProtocol
import Foundation

public struct DeviceIdentityProof: Equatable, Sendable {
    public let publicKey: String
    public let signature: String

    init(publicKey: String, signature: String) {
        self.publicKey = publicKey
        self.signature = signature
    }
}

public struct DeviceIdentityProofBuilder: Sendable {
    private let signingKey: any DeviceIdentitySigningKey

    public init(signingKey: any DeviceIdentitySigningKey) {
        self.signingKey = signingKey
    }

    public func makeProof(
        envelope: DeviceAuthenticationSignedEnvelopeV2
    ) async throws -> DeviceIdentityProof {
        let signedBytes: Data
        do {
            signedBytes = try DeviceAuthenticationProtocolV2.buildSignedBytes(envelope)
        } catch {
            throw DeviceIdentityError.invalidProof
        }

        let publicKey: String
        do {
            let bytes = try await signingKey.publicKeyX963()
            publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes)
            _ = try DeviceAuthenticationProtocolV2.validateP256PublicKey(publicKey)
        } catch {
            throw DeviceIdentityError.publicKeyUnavailable
        }

        let rawSignature: Data
        do {
            rawSignature = try await signingKey.sign(
                signedBytes,
                purpose: .deviceAuthenticationV2
            )
        } catch {
            throw DeviceIdentityError.signingFailed
        }
        let signature: String
        do {
            signature = try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(rawSignature)
            )
        } catch {
            throw DeviceIdentityError.invalidSignature
        }
        do {
            guard try DeviceAuthenticationProtocolV2.verifySignature(
                publicKey: publicKey,
                signature: signature,
                envelope: envelope
            ) else {
                throw DeviceIdentityError.invalidSignature
            }
        } catch {
            throw DeviceIdentityError.invalidSignature
        }
        return DeviceIdentityProof(publicKey: publicKey, signature: signature)
    }

    public func makeProof(
        envelope: DeviceLifecycleSignedEnvelopeV1
    ) async throws -> DeviceIdentityProof {
        let signedBytes: Data
        do {
            signedBytes = try DeviceLifecycleProtocolV1.buildSignedBytes(envelope)
        } catch {
            throw DeviceIdentityError.invalidProof
        }

        let publicKey: String
        do {
            let bytes = try await signingKey.publicKeyX963()
            publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes)
            _ = try DeviceAuthenticationProtocolV2.validateP256PublicKey(publicKey)
        } catch {
            throw DeviceIdentityError.publicKeyUnavailable
        }

        let rawSignature: Data
        do {
            rawSignature = try await signingKey.sign(
                signedBytes,
                purpose: .deviceLifecycleV1
            )
        } catch {
            throw DeviceIdentityError.signingFailed
        }
        let signature: String
        do {
            signature = try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(rawSignature)
            )
        } catch {
            throw DeviceIdentityError.invalidSignature
        }
        do {
            guard try DeviceLifecycleProtocolV1.verifySignature(
                publicKey: publicKey,
                signature: signature,
                envelope: envelope
            ) else {
                throw DeviceIdentityError.invalidSignature
            }
        } catch {
            throw DeviceIdentityError.invalidSignature
        }
        return DeviceIdentityProof(publicKey: publicKey, signature: signature)
    }

    public func makeProof(
        envelope: DeviceEnrollmentCommitmentSignedEnvelopeV1
    ) async throws -> DeviceIdentityProof {
        let signedBytes: Data
        do {
            signedBytes = try DeviceEnrollmentCommitmentProtocolV1.buildSignedBytes(envelope)
        } catch {
            throw DeviceIdentityError.invalidProof
        }

        let publicKey: String
        do {
            let bytes = try await signingKey.publicKeyX963()
            publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes)
            _ = try DeviceAuthenticationProtocolV2.validateP256PublicKey(publicKey)
        } catch {
            throw DeviceIdentityError.publicKeyUnavailable
        }

        let rawSignature: Data
        do {
            rawSignature = try await signingKey.sign(
                signedBytes,
                purpose: .deviceEnrollmentCommitmentV1
            )
        } catch {
            throw DeviceIdentityError.signingFailed
        }
        let signature: String
        do {
            signature = try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(rawSignature)
            )
            guard try DeviceEnrollmentCommitmentProtocolV1.verifySignature(
                publicKey: publicKey,
                signature: signature,
                envelope: envelope
            ) else {
                throw DeviceIdentityError.invalidSignature
            }
        } catch {
            throw DeviceIdentityError.invalidSignature
        }
        return DeviceIdentityProof(publicKey: publicKey, signature: signature)
    }
}
