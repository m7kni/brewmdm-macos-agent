import BrewMDMDeviceIdentity
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon device-identity root-helper adapter")
struct BrewMDMDaemonDeviceIdentityKeyProviderTests {
    @Test("loads the one root-helper-held identity without daemon-local persistence")
    func loadsRootHelperHeldIdentity() async throws {
        let signer = DaemonRootHelperSignerFixture()
        let provider = DarwinBrewMDMDaemonDeviceIdentityKeyProvider(
            rootHelperSigner: signer
        )

        let first = try await provider.loadOrCreateSigningKey()
        let second = try await provider.loadOrCreateSigningKey()

        #expect(first.backing == .systemKeychainRootHelper)
        #expect(second.backing == .systemKeychainRootHelper)
        #expect(try await first.publicKeyX963() == signer.publicKey)
        #expect(try await second.publicKeyX963() == signer.publicKey)
        #expect(signer.identityLoadCount == 2)
    }

    @Test("forwards closed signing purposes through the daemon adapter")
    func forwardsClosedSigningPurpose() async throws {
        let signer = DaemonRootHelperSignerFixture()
        let provider = DarwinBrewMDMDaemonDeviceIdentityKeyProvider(
            rootHelperSigner: signer
        )
        let key = try await provider.loadOrCreateSigningKey()
        let message = Data("daemon-root-helper-boundary".utf8)

        _ = try await key.sign(message, purpose: .deviceEnrollmentCommitmentV1)

        #expect(signer.signedMessages == [message])
        #expect(signer.purposes == [.deviceEnrollmentCommitmentV1])
    }
}

private final class DaemonRootHelperSignerFixture: DeviceIdentityRootHelperSigning,
    @unchecked Sendable
{
    private let privateKey = P256.Signing.PrivateKey()
    private(set) var identityLoadCount = 0
    private(set) var signedMessages = [Data]()
    private(set) var purposes = [DeviceIdentitySigningPurpose]()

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
        purposes.append(purpose)
        return try privateKey.signature(for: message).rawRepresentation
    }
}
