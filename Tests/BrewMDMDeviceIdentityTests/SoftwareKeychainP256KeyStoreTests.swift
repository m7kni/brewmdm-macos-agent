import BrewMDMProtocol
import CryptoKit
import Foundation
import Security
import Testing
@testable import BrewMDMDeviceIdentity

@Test("software fallback persists one signing key in an isolated Keychain item")
func softwareFallbackPersistsAndSigns() throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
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

@Test("software Keychain staged locator reloads and deletes only its isolated key")
func softwareKeychainStagedLocatorReloadsAndDeletes() throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let namespace = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    let locator = "lifecycle.rotation.\(UUID().uuidString.lowercased()).software-keychain"
    let store = NativeDeviceIdentityLocatedKeyStore(namespace: namespace)
    defer { deleteLocatedSoftwareTestKey(namespace: namespace, locator: locator) }

    let created = try store.createSigningKey(
        backing: .softwareKeychain,
        locator: locator
    )
    let reloaded = try #require(
        try store.loadSigningKey(backing: .softwareKeychain, locator: locator)
    )

    #expect(try created.publicKeyX963() == reloaded.publicKeyX963())
    #expect(try store.deleteSigningKey(backing: .softwareKeychain, locator: locator))
    #expect(try store.loadSigningKey(backing: .softwareKeychain, locator: locator) == nil)
    #expect(try !store.deleteSigningKey(backing: .softwareKeychain, locator: locator))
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

private func deleteLocatedSoftwareTestKey(namespace: String, locator: String) {
    deleteTestKey(applicationTag: Data((namespace + ".software-key." + locator).utf8))
}
