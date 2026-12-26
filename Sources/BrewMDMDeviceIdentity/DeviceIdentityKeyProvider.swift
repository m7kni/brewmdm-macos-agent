import BrewMDMProtocol
import CryptoKit
import Foundation

public enum DeviceIdentityError: String, Error, Equatable, Sendable {
    case keyCreationFailed = "key-creation-failed"
    case publicKeyUnavailable = "public-key-unavailable"
    case signingFailed = "signing-failed"
    case invalidSignature = "invalid-signature"
    case invalidProof = "invalid-proof"
    case invalidCredential = "invalid-credential"
}

extension DeviceIdentityError: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { rawValue }
    public var debugDescription: String { rawValue }
}

public enum DeviceIdentityKeyBacking: String, Codable, Equatable, Sendable {
    case systemKeychainRootHelper = "system-keychain-root-helper/v1"
}

public enum DeviceIdentitySigningPurpose: String, Codable, Equatable, Sendable {
    case deviceAuthenticationV2 = "device-authentication-v2"
    case deviceLifecycleV1 = "device-lifecycle-v1"
    case deviceEnrollmentCommitmentV1 = "device-enrollment-commitment-v1"
    case deviceEnrollmentCommitmentV2 = "device-enrollment-commitment-v2"
    case deviceEnrollmentBindingV5 = "device-enrollment-binding-v5"
    case endpointLogBatchV1 = "endpoint-log-batch-v1"
    case versionLockApplicationReceiptV1 = "version-lock-application-receipt-v1"
}

public protocol DeviceIdentitySigningKey: Sendable {
    var backing: DeviceIdentityKeyBacking { get }

    func publicKeyX963() async throws -> Data
    func sign(
        _ message: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data
}

public protocol DeviceIdentityRootHelperSigning: Sendable {
    func loadOrCreateDeviceIdentityPublicKeyX963() async throws -> Data
    func signDeviceIdentity(
        _ message: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data
}

public protocol DeviceIdentityKeyProvider: Sendable {
    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey
}

public struct ProductionDeviceIdentityKeyProvider: DeviceIdentityKeyProvider {
    private let rootHelperSigner: any DeviceIdentityRootHelperSigning

    public init(rootHelperSigner: any DeviceIdentityRootHelperSigning) {
        self.rootHelperSigner = rootHelperSigner
    }

    public func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey {
        do {
            let publicKey = try await rootHelperSigner
                .loadOrCreateDeviceIdentityPublicKeyX963()
            guard publicKey.count == DeviceAuthenticationV2Limits.publicKeyBytes,
                  publicKey.first == 0x04,
                  (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil
            else {
                throw DeviceIdentityError.keyCreationFailed
            }
            return RootHelperDeviceIdentitySigningKey(
                publicKey: publicKey,
                signer: rootHelperSigner
            )
        } catch {
            throw DeviceIdentityError.keyCreationFailed
        }
    }
}

private struct RootHelperDeviceIdentitySigningKey: DeviceIdentitySigningKey {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let publicKey: Data
    private let signer: any DeviceIdentityRootHelperSigning

    init(publicKey: Data, signer: any DeviceIdentityRootHelperSigning) {
        self.publicKey = publicKey
        self.signer = signer
    }

    func publicKeyX963() async throws -> Data {
        publicKey
    }

    func sign(
        _ message: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        do {
            let signatureBytes = try await signer.signDeviceIdentity(
                message,
                purpose: purpose
            )
            guard let signature = try? P256.Signing.ECDSASignature(
                rawRepresentation: signatureBytes
            ),
                let verifier = try? P256.Signing.PublicKey(
                    x963Representation: publicKey
                ),
                verifier.isValidSignature(signature, for: message)
            else {
                throw DeviceIdentityError.signingFailed
            }
            return signatureBytes
        } catch {
            throw DeviceIdentityError.signingFailed
        }
    }
}
