import BrewMDMProtocol
import CryptoKit
import Foundation
import Security
import Testing
@testable import BrewMDMDeviceIdentity

@Test("software fallback persists one signing key in an isolated Keychain item")
func softwareFallbackPersistsAndSigns() throws {
    let applicationTag = Data("com.brewmdm.tests.device-identity.\(UUID().uuidString)".utf8)
    defer { deleteTestKey(applicationTag: applicationTag) }
    let store = SoftwareKeychainP256KeyStore(
        applicationTag: applicationTag,
        label: "BrewMDM isolated device identity test key"
    )

    let first = try store.loadOrCreateSigningKey()
    let second = try store.loadOrCreateSigningKey()
    let publicKey = try first.publicKeyX963()
    let reloadedPublicKey = try second.publicKeyX963()

    #expect(first.backing == .softwareKeychain)
    #expect(publicKey == reloadedPublicKey)
    #expect(publicKey.count == 65)
    #expect(publicKey.first == 0x04)
    #expect(
        try DeviceAuthenticationProtocolV1.validateP256PublicKey(
            DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(publicKey)
        ) == publicKey
    )

    let message = Data("keychain signing boundary".utf8)
    let signatureBytes = try first.sign(message)
    let signature = try P256.Signing.ECDSASignature(rawRepresentation: signatureBytes)
    let verifier = try P256.Signing.PublicKey(x963Representation: publicKey)
    #expect(signatureBytes.count == 64)
    #expect(verifier.isValidSignature(signature, for: message))

    #expect(Mirror(reflecting: first).children.map(\.label) == ["backing"])
    #expect(Mirror(reflecting: first).children.first?.value as? String == "software-keychain")
}

private func deleteTestKey(applicationTag: Data) {
    let query: [CFString: Any] = [
        kSecClass: kSecClassKey,
        kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        kSecAttrApplicationTag: applicationTag,
    ]
    let status = SecItemDelete(query as CFDictionary)
    #expect(status == errSecSuccess || status == errSecItemNotFound)
}
