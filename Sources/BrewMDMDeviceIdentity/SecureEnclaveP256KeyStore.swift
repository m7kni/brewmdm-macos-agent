import BrewMDMProtocol
import CryptoKit
import Foundation
import Security

struct SecureEnclaveP256KeyStore: DeviceIdentityKeyStore {
    private let service: String
    private let account: String

    init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    func loadSigningKey() throws -> (any DeviceIdentitySigningKey)? {
        guard let representation = try loadRepresentation() else {
            return nil
        }
        do {
            return SecureEnclaveSigningKey(
                key: try SecureEnclave.P256.Signing.PrivateKey(
                    dataRepresentation: representation
                )
            )
        } catch {
            throw DeviceIdentityError.keyCreationFailed
        }
    }

    func createSigningKey() throws -> any DeviceIdentitySigningKey {
        let key: SecureEnclave.P256.Signing.PrivateKey
        do {
            key = try SecureEnclave.P256.Signing.PrivateKey()
        } catch {
            throw DeviceIdentityError.keyCreationFailed
        }
        let status = SecItemAdd(
            [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: account,
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecAttrSynchronizable: false,
                kSecValueData: key.dataRepresentation,
            ] as CFDictionary,
            nil
        )
        if status == errSecSuccess {
            return SecureEnclaveSigningKey(key: key)
        }
        if status == errSecDuplicateItem,
           let winner = try loadSigningKey()
        {
            return winner
        }
        throw DeviceIdentityError.keychainFailure
    }

    @discardableResult
    func deleteSigningKey() throws -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: false,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess {
            return true
        }
        if status == errSecItemNotFound {
            return false
        }
        throw DeviceIdentityError.keychainFailure
    }

    private func loadRepresentation() throws -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: false,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let representation = result as? Data else {
            throw DeviceIdentityError.keychainFailure
        }
        return representation
    }
}

private final class SecureEnclaveSigningKey: DeviceIdentitySigningKey,
    CustomReflectable, @unchecked Sendable
{
    let backing = DeviceIdentityKeyBacking.secureEnclave
    private let key: SecureEnclave.P256.Signing.PrivateKey

    init(key: SecureEnclave.P256.Signing.PrivateKey) {
        self.key = key
    }

    func publicKeyX963() throws -> Data {
        let bytes = key.publicKey.x963Representation
        guard bytes.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              bytes.first == 0x04
        else {
            throw DeviceIdentityError.publicKeyUnavailable
        }
        return bytes
    }

    func sign(_ message: Data) throws -> Data {
        do {
            return try key.signature(for: message).rawRepresentation
        } catch {
            throw DeviceIdentityError.signingFailed
        }
    }

    var customMirror: Mirror {
        Mirror(self, children: ["backing": "secure-enclave"], displayStyle: .class)
    }
}
