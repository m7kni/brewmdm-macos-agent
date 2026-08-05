import BrewMDMXPC
import CryptoKit
import Foundation
import Security

public final class BrewMDMSystemKeychainDeviceIdentityCustody:
    BrewMDMRootHelperDeviceIdentityCustody, @unchecked Sendable
{
    private static let systemKeychainPath = "/Library/Keychains/System.keychain"
    private static let applicationTag = Data(
        "uk.brewmdm.root-helper.device-identity.v1".utf8
    )
    private static let keyLabel = "BrewMDM root-helper device identity v1"

    private let lock = NSLock()

    public init() {}

    public func identity() throws -> BrewMDMRootHelperDeviceIdentityResult {
        try lock.withLock {
            let key = try loadOrCreateKey()
            return BrewMDMRootHelperDeviceIdentityResult(
                custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
                publicKeyX963: try publicKeyX963(for: key)
            )
        }
    }

    public func sign(
        message: Data,
        purpose _: BrewMDMRootHelperDeviceIdentitySigningPurpose
    ) throws -> BrewMDMRootHelperDeviceIdentitySigningResult {
        try lock.withLock {
            let key = try loadOrCreateKey()
            let publicKey = try publicKeyX963(for: key)
            let algorithm = SecKeyAlgorithm.ecdsaSignatureMessageX962SHA256
            guard SecKeyIsAlgorithmSupported(key, .sign, algorithm) else {
                throw BrewMDMRootHelperDeviceIdentityCustodyError.signingFailed
            }
            var signingError: Unmanaged<CFError>?
            guard let derSignature = SecKeyCreateSignature(
                key,
                algorithm,
                message as CFData,
                &signingError
            ) as Data? else {
                throw BrewMDMRootHelperDeviceIdentityCustodyError.signingFailed
            }
            let signature: Data
            do {
                signature = try P256.Signing.ECDSASignature(
                    derRepresentation: derSignature
                ).rawRepresentation
            } catch {
                throw BrewMDMRootHelperDeviceIdentityCustodyError.signingFailed
            }
            return BrewMDMRootHelperDeviceIdentitySigningResult(
                custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
                publicKeyX963: publicKey,
                signatureP1363: signature
            )
        }
    }

    private func loadOrCreateKey() throws -> SecKey {
        let keychain = try openSystemKeychain()
        if let key = try loadKey(from: keychain) {
            return key
        }

        var trustedApplication: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &trustedApplication) == errSecSuccess,
              let trustedApplication
        else {
            throw BrewMDMRootHelperDeviceIdentityCustodyError.custodyUnavailable
        }
        var access: SecAccess?
        guard SecAccessCreate(
            Self.keyLabel as CFString,
            [trustedApplication] as CFArray,
            &access
        ) == errSecSuccess,
              let access
        else {
            throw BrewMDMRootHelperDeviceIdentityCustodyError.custodyUnavailable
        }

        let privateAttributes: [CFString: Any] = [
            kSecAttrIsPermanent: true,
            kSecAttrIsExtractable: false,
            kSecAttrApplicationTag: Self.applicationTag,
            kSecAttrLabel: Self.keyLabel,
            kSecAttrAccess: access,
        ]
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecUseKeychain: keychain,
            kSecPrivateKeyAttrs: privateAttributes,
        ]
        var creationError: Unmanaged<CFError>?
        if let key = SecKeyCreateRandomKey(attributes as CFDictionary, &creationError) {
            return key
        }
        if let creationError,
           CFErrorGetCode(creationError.takeRetainedValue()) == errSecDuplicateItem,
           let winner = try loadKey(from: keychain)
        {
            return winner
        }
        throw BrewMDMRootHelperDeviceIdentityCustodyError.custodyUnavailable
    }

    private func openSystemKeychain() throws -> SecKeychain {
        var keychain: SecKeychain?
        guard SecKeychainOpen(Self.systemKeychainPath, &keychain) == errSecSuccess,
              let keychain
        else {
            throw BrewMDMRootHelperDeviceIdentityCustodyError.custodyUnavailable
        }
        return keychain
    }

    private func loadKey(from keychain: SecKeychain) throws -> SecKey? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag: Self.applicationTag,
            kSecUseKeychain: keychain,
            kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess,
              let result,
              CFGetTypeID(result) == SecKeyGetTypeID()
        else {
            throw BrewMDMRootHelperDeviceIdentityCustodyError.custodyUnavailable
        }
        return unsafeDowncast(result, to: SecKey.self)
    }

    private func publicKeyX963(for privateKey: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw BrewMDMRootHelperDeviceIdentityCustodyError.custodyUnavailable
        }
        var exportError: Unmanaged<CFError>?
        guard let representation = SecKeyCopyExternalRepresentation(
                publicKey,
                &exportError
              ) as Data?,
              representation.first == 0x04,
              (try? P256.Signing.PublicKey(x963Representation: representation)) != nil
        else {
            throw BrewMDMRootHelperDeviceIdentityCustodyError.custodyUnavailable
        }
        return representation
    }
}
