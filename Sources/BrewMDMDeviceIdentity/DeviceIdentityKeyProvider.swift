import CryptoKit
import Foundation

public enum DeviceIdentityKeyBacking: String, Codable, Equatable, Sendable {
    case secureEnclave = "secure-enclave"
    case softwareKeychain = "software-keychain"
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
    private let loader: @Sendable () throws -> any DeviceIdentitySigningKey

    public init() {
        self.init(keychainNamespace: "com.brewmdm.agent.device-identity.v1")
    }

    init(keychainNamespace: String) {
        let lifecycleProvider = DeviceIdentityLifecycleKeyProvider(
            keychainNamespace: keychainNamespace
        )
        self.loader = {
            try lifecycleProvider.loadOrCreateActiveSigningKey()
        }
    }

    init(
        secureEnclaveIsAvailable: @escaping @Sendable () -> Bool,
        secureEnclaveStore: any DeviceIdentityKeyStore,
        softwareKeychainStore: any DeviceIdentityKeyStore
    ) {
        self.loader = {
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
        }
    }

    public func loadOrCreateSigningKey() throws -> any DeviceIdentitySigningKey {
        do {
            return try loader()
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
