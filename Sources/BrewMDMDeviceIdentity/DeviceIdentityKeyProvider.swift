import CryptoKit
import Foundation

public enum DeviceIdentityKeyBacking: Equatable, Sendable {
    case secureEnclave
    case softwareKeychain
}

public protocol DeviceIdentitySigningKey: Sendable {
    var backing: DeviceIdentityKeyBacking { get }

    func publicKeyX963() throws -> Data
    func sign(_ message: Data) throws -> Data
}

protocol DeviceIdentityKeyStore: Sendable {
    func loadSigningKey() throws -> (any DeviceIdentitySigningKey)?
    func createSigningKey() throws -> any DeviceIdentitySigningKey
}

public protocol DeviceIdentityKeyProvider: Sendable {
    func loadOrCreateSigningKey() throws -> any DeviceIdentitySigningKey
}

public struct ProductionDeviceIdentityKeyProvider: DeviceIdentityKeyProvider {
    private let secureEnclaveIsAvailable: @Sendable () -> Bool
    private let secureEnclaveStore: any DeviceIdentityKeyStore
    private let softwareKeychainStore: any DeviceIdentityKeyStore

    public init() {
        self.init(keychainNamespace: "com.brewmdm.agent.device-identity.v1")
    }

    init(keychainNamespace: String) {
        self.init(
            secureEnclaveIsAvailable: { SecureEnclave.isAvailable },
            secureEnclaveStore: SecureEnclaveP256KeyStore(
                service: keychainNamespace + ".secure-enclave",
                account: "signing-key"
            ),
            softwareKeychainStore: SoftwareKeychainP256KeyStore(
                applicationTag: Data((keychainNamespace + ".software-key").utf8),
                label: "BrewMDM agent device identity signing key"
            )
        )
    }

    init(
        secureEnclaveIsAvailable: @escaping @Sendable () -> Bool,
        secureEnclaveStore: any DeviceIdentityKeyStore,
        softwareKeychainStore: any DeviceIdentityKeyStore
    ) {
        self.secureEnclaveIsAvailable = secureEnclaveIsAvailable
        self.secureEnclaveStore = secureEnclaveStore
        self.softwareKeychainStore = softwareKeychainStore
    }

    public func loadOrCreateSigningKey() throws -> any DeviceIdentitySigningKey {
        do {
            let existingSecureEnclaveKey = try secureEnclaveStore.loadSigningKey()
            let existingSoftwareKey = try softwareKeychainStore.loadSigningKey()
            switch (existingSecureEnclaveKey, existingSoftwareKey) {
            case (.some, .some):
                throw DeviceIdentityError.keyCreationFailed
            case (.some(let key), .none), (.none, .some(let key)):
                return key
            case (.none, .none):
                break
            }
            if secureEnclaveIsAvailable() {
                return try secureEnclaveStore.createSigningKey()
            }
            return try softwareKeychainStore.createSigningKey()
        } catch {
            throw DeviceIdentityError.keyCreationFailed
        }
    }
}

extension DeviceIdentityKeyStore {
    func loadOrCreateSigningKey() throws -> any DeviceIdentitySigningKey {
        if let existing = try loadSigningKey() {
            return existing
        }
        return try createSigningKey()
    }
}
