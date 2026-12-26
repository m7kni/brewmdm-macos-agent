import BrewMDMXPC
import BrewMDMBuild
import CryptoKit
import Foundation
import Security

public final class BrewMDMSystemKeychainDeviceIdentityCustody:
    BrewMDMRootHelperDeviceIdentityCustody, @unchecked Sendable
{
    private static let systemKeychainPath = "/Library/Keychains/System.keychain"
    private static let applicationTag = Data(
        "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).root-helper.device-identity.v1".utf8
    )
    private static let keyLabel = "BrewMDM root-helper device identity v1"

    private let lock = NSLock()
    private let recoveryObserver: @Sendable () -> Void

    public init(recoveryObserver: @escaping @Sendable () -> Void = {}) {
        self.recoveryObserver = recoveryObserver
    }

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
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose
    ) throws -> BrewMDMRootHelperDeviceIdentitySigningResult {
        try lock.withLock {
            let key = try loadOrCreateKey()
            let publicKey = try publicKeyX963(for: key)
            let algorithm = SecKeyAlgorithm.ecdsaSignatureMessageX962SHA256
            guard purpose.admits(message, publicKey: publicKey),
                  SecKeyIsAlgorithmSupported(key, .sign, algorithm) else {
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
        return try BrewMDMSystemKeychainDeviceIdentityRecovery.loadOrCreate(
            loadExisting: { try loadKey(from: keychain) },
            verifyExisting: { try verifyKeyCanSign($0) },
            deleteExisting: { try deleteKey($0, from: keychain) },
            create: { try createKey(in: keychain) },
            onACLRefusalRecovery: recoveryObserver
        )
    }

    private func createKey(in keychain: SecKeychain) throws -> SecKey {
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

    private func verifyKeyCanSign(_ key: SecKey) throws {
        let algorithm = SecKeyAlgorithm.ecdsaSignatureMessageX962SHA256
        guard SecKeyIsAlgorithmSupported(key, .sign, algorithm) else {
            throw BrewMDMRootHelperDeviceIdentityCustodyError.signingFailed
        }
        var signingError: Unmanaged<CFError>?
        guard SecKeyCreateSignature(
            key,
            algorithm,
            Data("BrewMDM device identity key health check v1".utf8) as CFData,
            &signingError
        ) != nil
        else {
            if let signingError {
                throw BrewMDMSystemKeychainDeviceIdentityRecoveryFailure.signingStatus(
                    OSStatus(CFErrorGetCode(signingError.takeRetainedValue()))
                )
            }
            throw BrewMDMRootHelperDeviceIdentityCustodyError.signingFailed
        }
    }

    private func deleteKey(_ key: SecKey, from keychain: SecKeychain) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag: Self.applicationTag,
            kSecUseKeychain: keychain,
            kSecValueRef: key,
        ]
        guard SecItemDelete(query as CFDictionary) == errSecSuccess else {
            throw BrewMDMRootHelperDeviceIdentityCustodyError.custodyUnavailable
        }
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

enum BrewMDMSystemKeychainDeviceIdentityRecoveryFailure: Error, Equatable,
    Sendable
{
    case signingStatus(OSStatus)
}

enum BrewMDMSystemKeychainDeviceIdentityRecovery {
    static func loadOrCreate<Key>(
        loadExisting: () throws -> Key?,
        verifyExisting: (Key) throws -> Void,
        deleteExisting: (Key) throws -> Void,
        create: () throws -> Key,
        onACLRefusalRecovery: () -> Void = {}
    ) throws -> Key {
        guard let existingKey = try loadExisting() else {
            return try create()
        }
        do {
            try verifyExisting(existingKey)
            return existingKey
        } catch let error as BrewMDMSystemKeychainDeviceIdentityRecoveryFailure {
            guard case let .signingStatus(status) = error,
                  status == errSecInteractionNotAllowed
            else {
                throw error
            }
            try deleteExisting(existingKey)
            let freshKey = try create()
            onACLRefusalRecovery()
            return freshKey
        }
    }
}
