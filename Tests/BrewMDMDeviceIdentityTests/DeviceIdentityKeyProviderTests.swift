import CryptoKit
import Foundation
import Security
import Testing
@testable import BrewMDMDeviceIdentity

@Test("Secure Enclave is preferred when it is available")
func secureEnclaveIsPreferredWhenAvailable() throws {
    let expectedKey = TestSigningKey(backing: .secureEnclave)
    let provider = ProductionDeviceIdentityKeyProvider(
        secureEnclaveIsAvailable: { true },
        secureEnclaveStore: CreatingKeyStore(key: expectedKey),
        softwareKeychainStore: EmptyKeyStore()
    )

    let key = try provider.loadOrCreateSigningKey()

    #expect(key.backing == .secureEnclave)
    #expect(try key.publicKeyX963() == TestSigningKey.publicKey)
}

@Test("software Keychain is used when Secure Enclave is unavailable")
func softwareKeychainIsUsedWhenSecureEnclaveIsUnavailable() throws {
    let expectedKey = TestSigningKey(backing: .softwareKeychain)
    let provider = ProductionDeviceIdentityKeyProvider(
        secureEnclaveIsAvailable: { false },
        secureEnclaveStore: EmptyKeyStore(),
        softwareKeychainStore: CreatingKeyStore(key: expectedKey)
    )

    let key = try provider.loadOrCreateSigningKey()

    #expect(key.backing == .softwareKeychain)
    #expect(try key.publicKeyX963() == TestSigningKey.publicKey)
}

@Test("an available Secure Enclave failure is fixed and never silently downgraded")
func availableSecureEnclaveFailureIsFixedAndDoesNotDowngrade() {
    let secret = "private-key-material-must-not-escape"
    let provider = ProductionDeviceIdentityKeyProvider(
        secureEnclaveIsAvailable: { true },
        secureEnclaveStore: LeakingKeyStore(secret: secret),
        softwareKeychainStore: UnusedKeyStore()
    )

    do {
        _ = try provider.loadOrCreateSigningKey()
        Issue.record("expected the Secure Enclave failure to fail closed")
    } catch {
        #expect(error as? DeviceIdentityError == .keyCreationFailed)
        #expect(!String(describing: error).contains(secret))
        #expect(!String(reflecting: error).contains(secret))
    }
}

@Test("production composition chooses the strongest available key backing")
func productionCompositionChoosesStrongestAvailableBacking() throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let namespace = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    defer { deleteProductionCompositionTestKeys(namespace: namespace) }
    let provider = ProductionDeviceIdentityKeyProvider(keychainNamespace: namespace)

    let key = try provider.loadOrCreateSigningKey()

    #expect(key.backing == (SecureEnclave.isAvailable ? .secureEnclave : .softwareKeychain))
}

@Test("production composition follows the promoted lifecycle active pointer")
func productionCompositionFollowsPromotedLifecyclePointer() throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let namespace = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    let operationID = UUID()
    defer { deletePromotedLifecycleTestKeys(namespace: namespace, operationID: operationID) }
    let lifecycle = DeviceIdentityLifecycleKeyProvider(keychainNamespace: namespace)
    _ = try lifecycle.loadOrCreateActiveSigningKey()
    let staged = try lifecycle.stage(operationID: operationID, kind: .rotation)
    let stagedPublicKey = try #require(staged.stagedSigningKey).publicKeyX963()
    _ = try lifecycle.record(
        evidence: .serverCommitted,
        operationID: operationID,
        kind: .rotation
    )

    let production = ProductionDeviceIdentityKeyProvider(keychainNamespace: namespace)
    let loaded = try production.loadOrCreateSigningKey()

    #expect(try loaded.publicKeyX963() == stagedPublicKey)
}

@Test("an existing software identity is not rotated when Secure Enclave becomes available")
func existingSoftwareIdentityIsNotRotatedToSecureEnclave() throws {
    let provider = ProductionDeviceIdentityKeyProvider(
        secureEnclaveIsAvailable: { true },
        secureEnclaveStore: EmptyKeyStore(),
        softwareKeychainStore: ExistingKeyStore(
            key: TestSigningKey(backing: .softwareKeychain)
        )
    )

    let key = try provider.loadOrCreateSigningKey()

    #expect(key.backing == .softwareKeychain)
}

@Test("an unavailable existing Secure Enclave identity fails closed without replacement")
func unavailableExistingSecureEnclaveIdentityFailsClosed() {
    let secret = "opaque-secure-enclave-reference"
    let provider = ProductionDeviceIdentityKeyProvider(
        secureEnclaveIsAvailable: { false },
        secureEnclaveStore: LeakingKeyStore(secret: secret),
        softwareKeychainStore: UnusedKeyStore()
    )

    do {
        _ = try provider.loadOrCreateSigningKey()
        Issue.record("expected the persisted Secure Enclave identity to fail closed")
    } catch {
        #expect(error as? DeviceIdentityError == .keyCreationFailed)
        #expect(!String(describing: error).contains(secret))
    }
}

@Test("conflicting persisted key backings fail closed")
func conflictingPersistedKeyBackingsFailClosed() {
    let provider = ProductionDeviceIdentityKeyProvider(
        secureEnclaveIsAvailable: { true },
        secureEnclaveStore: ExistingKeyStore(
            key: TestSigningKey(backing: .secureEnclave)
        ),
        softwareKeychainStore: ExistingKeyStore(
            key: TestSigningKey(backing: .softwareKeychain)
        )
    )

    #expect(throws: DeviceIdentityError.keyCreationFailed) {
        _ = try provider.loadOrCreateSigningKey()
    }
}

private final class TestSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    static let publicKey = Data([0x04] + Array(repeating: 0x01, count: 64))

    let backing: DeviceIdentityKeyBacking

    init(backing: DeviceIdentityKeyBacking) {
        self.backing = backing
    }

    func publicKeyX963() throws -> Data {
        Self.publicKey
    }

    func sign(_ message: Data) throws -> Data {
        Data(repeating: 0x01, count: 64)
    }
}

private struct ExistingKeyStore: DeviceIdentityKeyStore {
    let key: any DeviceIdentitySigningKey

    func loadSigningKey() throws -> (any DeviceIdentitySigningKey)? {
        key
    }

    func createSigningKey() throws -> any DeviceIdentitySigningKey {
        throw TestKeyStoreError.unexpectedUse
    }
}

private struct CreatingKeyStore: DeviceIdentityKeyStore {
    let key: any DeviceIdentitySigningKey

    func loadSigningKey() throws -> (any DeviceIdentitySigningKey)? {
        nil
    }

    func createSigningKey() throws -> any DeviceIdentitySigningKey {
        key
    }
}

private struct EmptyKeyStore: DeviceIdentityKeyStore {
    func loadSigningKey() throws -> (any DeviceIdentitySigningKey)? {
        nil
    }

    func createSigningKey() throws -> any DeviceIdentitySigningKey {
        throw TestKeyStoreError.unexpectedUse
    }
}

private struct UnusedKeyStore: DeviceIdentityKeyStore {
    func loadSigningKey() throws -> (any DeviceIdentitySigningKey)? {
        throw TestKeyStoreError.unexpectedUse
    }

    func createSigningKey() throws -> any DeviceIdentitySigningKey {
        throw TestKeyStoreError.unexpectedUse
    }
}

private struct LeakingKeyStore: DeviceIdentityKeyStore {
    let secret: String

    func loadSigningKey() throws -> (any DeviceIdentitySigningKey)? {
        throw LeakingKeyStoreError.details(secret)
    }

    func createSigningKey() throws -> any DeviceIdentitySigningKey {
        throw LeakingKeyStoreError.details(secret)
    }
}

private enum TestKeyStoreError: Error {
    case unexpectedUse
}

private enum LeakingKeyStoreError: Error {
    case details(String)
}

private func deleteProductionCompositionTestKeys(namespace: String) {
    let secureEnclaveQuery: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: namespace + ".secure-enclave",
        kSecAttrAccount: "signing-key",
    ]
    let softwareQuery: [CFString: Any] = [
        kSecClass: kSecClassKey,
        kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        kSecAttrApplicationTag: Data((namespace + ".software-key").utf8),
    ]
    for query in [secureEnclaveQuery, softwareQuery] {
        let status = SecItemDelete(query as CFDictionary)
        #expect(status == errSecSuccess || status == errSecItemNotFound)
    }
    let lifecycleQuery: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: namespace + ".lifecycle-state",
    ]
    let lifecycleStatus = SecItemDelete(lifecycleQuery as CFDictionary)
    #expect(lifecycleStatus == errSecSuccess || lifecycleStatus == errSecItemNotFound)
    DeviceIdentityLifecycleFileLock.removeFileIfPresent(
        identifier: namespace + ".lifecycle-state"
    )
}

private func deletePromotedLifecycleTestKeys(namespace: String, operationID: UUID) {
    deleteProductionCompositionTestKeys(namespace: namespace)
    let store = NativeDeviceIdentityLocatedKeyStore(namespace: namespace)
    for backing in [
        DeviceIdentityKeyBacking.secureEnclave,
        .softwareKeychain,
    ] {
        for locator in [
            "lifecycle.rotation.\(operationID.uuidString.lowercased()).secure-enclave",
            "lifecycle.rotation.\(operationID.uuidString.lowercased()).software-keychain",
        ] {
            _ = try? store.deleteSigningKey(backing: backing, locator: locator)
        }
    }
    let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: namespace + ".lifecycle-state",
    ]
    let status = SecItemDelete(query as CFDictionary)
    #expect(status == errSecSuccess || status == errSecItemNotFound)
}
