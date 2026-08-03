import CryptoKit
import Foundation
import Security
import Testing
@testable import BrewMDMDeviceIdentity

@Test(
    "Secure Enclave signing key reloads from a protected Keychain reference",
    .enabled(if: SecureEnclave.isAvailable)
)
func secureEnclaveSigningKeyReloadsFromKeychainReference() throws {
    let service = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    let account = "secure-enclave-signing-key"
    defer { deleteTestReference(service: service, account: account) }
    let store = SecureEnclaveP256KeyStore(service: service, account: account)

    let first = try store.loadOrCreateSigningKey()
    let second = try store.loadOrCreateSigningKey()
    let publicKey = try first.publicKeyX963()
    let reloadedPublicKey = try second.publicKeyX963()
    let message = Data("secure enclave signing boundary".utf8)
    let signatureBytes = try first.sign(message)
    let signature = try P256.Signing.ECDSASignature(rawRepresentation: signatureBytes)
    let verifier = try P256.Signing.PublicKey(x963Representation: publicKey)

    #expect(first.backing == .secureEnclave)
    #expect(publicKey == reloadedPublicKey)
    #expect(publicKey.count == 65)
    #expect(publicKey.first == 0x04)
    #expect(signatureBytes.count == 64)
    #expect(verifier.isValidSignature(signature, for: message))
    #expect(Mirror(reflecting: first).children.map(\.label) == ["backing"])
    #expect(Mirror(reflecting: first).children.first?.value as? String == "secure-enclave")
}

private func deleteTestReference(service: String, account: String) {
    let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: service,
        kSecAttrAccount: account,
    ]
    let status = SecItemDelete(query as CFDictionary)
    #expect(status == errSecSuccess || status == errSecItemNotFound)
}
