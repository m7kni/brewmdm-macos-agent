import BrewMDMProtocol
import CryptoKit
import Foundation
import Security

public enum DeviceIdentityError: String, Error, Equatable, Sendable {
    case keychainFailure = "keychain-failure"
    case keyCreationFailed = "key-creation-failed"
    case publicKeyUnavailable = "public-key-unavailable"
    case signingFailed = "signing-failed"
    case invalidSignature = "invalid-signature"
    case invalidProof = "invalid-proof"
    case invalidCredential = "invalid-credential"
    case lifecycleConflict = "lifecycle-conflict"
}

extension DeviceIdentityError: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { rawValue }
    public var debugDescription: String { rawValue }
}

struct SoftwareKeychainP256KeyStore: DeviceIdentityKeyStore {
    private let applicationTag: Data
    private let label: String

    init(applicationTag: Data, label: String) {
        self.applicationTag = applicationTag
        self.label = label
    }

    func loadSigningKey() throws -> (any DeviceIdentitySigningKey)? {
        try loadKey().map { SoftwareKeychainSigningKey(key: $0) }
    }

    func createSigningKey() throws -> any DeviceIdentitySigningKey {
        let privateAttributes: [CFString: Any] = [
            kSecAttrIsPermanent: true,
            kSecAttrApplicationTag: applicationTag,
            kSecAttrLabel: label,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: privateAttributes,
        ]
        var creationError: Unmanaged<CFError>?
        if let key = SecKeyCreateRandomKey(attributes as CFDictionary, &creationError) {
            return SoftwareKeychainSigningKey(key: key)
        }
        let creationStatus = creationError.map { CFErrorGetCode($0.takeRetainedValue()) }
        if let creationStatus,
           creationStatus == errSecDuplicateItem,
           let winner = try loadSigningKey()
        {
            return winner
        }
        throw DeviceIdentityError.keyCreationFailed
    }

    @discardableResult
    func deleteSigningKey() throws -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag: applicationTag,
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

    private func loadKey() throws -> SecKey? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag: applicationTag,
            kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let result else {
            throw DeviceIdentityError.keychainFailure
        }
        guard CFGetTypeID(result) == SecKeyGetTypeID() else {
            throw DeviceIdentityError.keychainFailure
        }
        return unsafeDowncast(result, to: SecKey.self)
    }
}

private final class SoftwareKeychainSigningKey: DeviceIdentitySigningKey,
    CustomReflectable, @unchecked Sendable
{
    let backing = DeviceIdentityKeyBacking.softwareKeychain
    private let key: SecKey

    init(key: SecKey) {
        self.key = key
    }

    func publicKeyX963() throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key) else {
            throw DeviceIdentityError.publicKeyUnavailable
        }
        var exportError: Unmanaged<CFError>?
        guard let bytes = SecKeyCopyExternalRepresentation(publicKey, &exportError) as Data?,
              bytes.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              bytes.first == 0x04,
              (try? P256.Signing.PublicKey(x963Representation: bytes)) != nil
        else {
            throw DeviceIdentityError.publicKeyUnavailable
        }
        return bytes
    }

    func sign(_ message: Data) throws -> Data {
        let algorithm = SecKeyAlgorithm.ecdsaSignatureMessageX962SHA256
        guard SecKeyIsAlgorithmSupported(key, .sign, algorithm) else {
            throw DeviceIdentityError.signingFailed
        }
        var signingError: Unmanaged<CFError>?
        guard let der = SecKeyCreateSignature(
            key,
            algorithm,
            message as CFData,
            &signingError
        ) as Data? else {
            throw DeviceIdentityError.signingFailed
        }
        do {
            return try P256.Signing.ECDSASignature(derRepresentation: der).rawRepresentation
        } catch {
            throw DeviceIdentityError.invalidSignature
        }
    }

    var customMirror: Mirror {
        Mirror(self, children: ["backing": "software-keychain"], displayStyle: .class)
    }
}
