import CryptoKit
import Foundation
import Testing
@testable import BrewMDMDeviceIdentity

@Test("production identity uses only root-helper system Keychain custody")
func productionIdentityUsesOnlyRootHelperSystemKeychainCustody() async throws {
    let signer = RootHelperSignerFixture()
    let provider = ProductionDeviceIdentityKeyProvider(rootHelperSigner: signer)

    let key = try await provider.loadOrCreateSigningKey()

    #expect(key.backing == .systemKeychainRootHelper)
    #expect(key.backing.rawValue == "system-keychain-root-helper/v1")
    #expect(try await key.publicKeyX963() == signer.publicKey)
    #expect(signer.identityLoadCount == 1)
}

@Test("signing purposes are a closed protocol vocabulary")
func signingPurposesAreClosedProtocolVocabulary() {
    #expect(
        DeviceIdentitySigningPurpose.deviceAuthenticationV2.rawValue
            == "device-authentication-v2"
    )
    #expect(
        DeviceIdentitySigningPurpose.deviceLifecycleV1.rawValue
            == "device-lifecycle-v1"
    )
    #expect(
        DeviceIdentitySigningPurpose.deviceEnrollmentCommitmentV1.rawValue
            == "device-enrollment-commitment-v1"
    )
    #expect(
        DeviceIdentitySigningPurpose.endpointLogBatchV1.rawValue
            == "endpoint-log-batch-v1"
    )
    #expect(
        DeviceIdentitySigningPurpose.versionLockApplicationReceiptV1.rawValue
            == "version-lock-application-receipt-v1"
    )
    #expect(DeviceIdentitySigningPurpose(rawValue: "arbitrary") == nil)
}

@Test("signing delegates bytes and purpose to the root helper")
func signingDelegatesBytesAndPurposeToRootHelper() async throws {
    let signer = RootHelperSignerFixture()
    let key = try await ProductionDeviceIdentityKeyProvider(
        rootHelperSigner: signer
    ).loadOrCreateSigningKey()
    let message = Data("closed-purpose-message".utf8)

    let signature = try await key.sign(message, purpose: .endpointLogBatchV1)

    #expect(signer.signedMessages == [message])
    #expect(signer.signingPurposes == [.endpointLogBatchV1])
    #expect(
        try P256.Signing.PublicKey(x963Representation: signer.publicKey)
            .isValidSignature(
                P256.Signing.ECDSASignature(rawRepresentation: signature),
                for: message
            )
    )
}

@Test("invalid root-helper public keys fail with a fixed custody error")
func invalidRootHelperPublicKeysFailWithFixedCustodyError() async {
    let secret = "root-helper-custody-detail-must-not-escape"
    let provider = ProductionDeviceIdentityKeyProvider(
        rootHelperSigner: InvalidRootHelperSignerFixture(secret: secret)
    )

    do {
        _ = try await provider.loadOrCreateSigningKey()
        Issue.record("expected invalid root-helper identity to fail closed")
    } catch {
        #expect(error as? DeviceIdentityError == .keyCreationFailed)
        #expect(!String(describing: error).contains(secret))
        #expect(!String(reflecting: error).contains(secret))
    }
}

@Test("invalid root-helper signatures fail with a fixed signing error")
func invalidRootHelperSignaturesFailWithFixedSigningError() async throws {
    let signer = RootHelperSignerFixture(signatureOverride: Data(repeating: 0, count: 64))
    let key = try await ProductionDeviceIdentityKeyProvider(
        rootHelperSigner: signer
    ).loadOrCreateSigningKey()

    await #expect(throws: DeviceIdentityError.signingFailed) {
        _ = try await key.sign(Data("message".utf8), purpose: .deviceAuthenticationV2)
    }
}

private final class RootHelperSignerFixture: DeviceIdentityRootHelperSigning,
    @unchecked Sendable
{
    private let privateKey = P256.Signing.PrivateKey()
    private let signatureOverride: Data?
    private(set) var identityLoadCount = 0
    private(set) var signedMessages = [Data]()
    private(set) var signingPurposes = [DeviceIdentitySigningPurpose]()

    init(signatureOverride: Data? = nil) {
        self.signatureOverride = signatureOverride
    }

    var publicKey: Data { privateKey.publicKey.x963Representation }

    func loadOrCreateDeviceIdentityPublicKeyX963() async throws -> Data {
        identityLoadCount += 1
        return publicKey
    }

    func signDeviceIdentity(
        _ message: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        signedMessages.append(message)
        signingPurposes.append(purpose)
        if let signatureOverride { return signatureOverride }
        return try privateKey.signature(for: message).rawRepresentation
    }
}

private struct InvalidRootHelperSignerFixture: DeviceIdentityRootHelperSigning {
    let secret: String

    func loadOrCreateDeviceIdentityPublicKeyX963() async throws -> Data {
        throw InvalidRootHelperSignerError.details(secret)
    }

    func signDeviceIdentity(
        _: Data,
        purpose _: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        throw InvalidRootHelperSignerError.details(secret)
    }
}

private enum InvalidRootHelperSignerError: Error {
    case details(String)
}
