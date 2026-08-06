import BrewMDMDeviceIdentity
import BrewMDMMacOSProcess
import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMDaemon

struct HomebrewRemoteOperationCompositionTests {
    @Test("target authority rereads the binding and signing key")
    func targetAuthorityRereadsSources() async throws {
        let key = CompositionSigningKey()
        let fingerprint = Data(SHA256.hash(data: try await key.publicKeyX963()))
        let first = try binding(
            deviceID: "10000000-0000-4000-8000-000000000001",
            fingerprint: fingerprint
        )
        let second = try binding(
            deviceID: "10000000-0000-4000-8000-000000000002",
            fingerprint: fingerprint
        )
        let bindingStore = CompositionBindingStore([first, second])
        let keyProvider = CompositionKeyProvider([key, key])
        let provider = HomebrewRemoteTargetBindingProvider(
            bindingStore: bindingStore,
            keyProvider: keyProvider
        )

        let firstAuthority = try await provider.currentTargetBinding()
        let secondAuthority = try await provider.currentTargetBinding()

        #expect(firstAuthority.endpointID == first.deviceID)
        #expect(secondAuthority.endpointID == second.deviceID)
        #expect(bindingStore.readCount == 2)
        #expect(await keyProvider.loadCount == 2)
    }

    @Test("target authority fails closed when the live signing key changes")
    func targetAuthorityRejectsChangedKey() async throws {
        let enrolledKey = CompositionSigningKey()
        let replacementKey = CompositionSigningKey()
        let enrolledFingerprint = Data(
            SHA256.hash(data: try await enrolledKey.publicKeyX963())
        )
        let provider = HomebrewRemoteTargetBindingProvider(
            bindingStore: CompositionBindingStore([
                try binding(
                    deviceID: "10000000-0000-4000-8000-000000000001",
                    fingerprint: enrolledFingerprint
                ),
            ]),
            keyProvider: CompositionKeyProvider([replacementKey])
        )

        await #expect(throws: HomebrewRemoteOperationCompositionError.unavailable) {
            try await provider.currentTargetBinding()
        }
    }

    private func binding(
        deviceID: String,
        fingerprint: Data
    ) throws -> BrewMDMEnrollmentBinding {
        try BrewMDMEnrollmentBinding(
            origin: "https://control.example.test",
            instanceID: "20000000-0000-4000-8000-000000000001",
            deviceID: deviceID,
            keyID: "30000000-0000-4000-8000-000000000001",
            keyFingerprint: fingerprint,
            deviceAuthorityVersion: 1,
            expectedPolicyKeyEpoch: 1
        )
    }
}

private final class CompositionBindingStore:
    BrewMDMEnrollmentBindingStoring, @unchecked Sendable
{
    private let lock = NSLock()
    private var bindings: [BrewMDMEnrollmentBinding]
    private var reads = 0

    init(_ bindings: [BrewMDMEnrollmentBinding]) {
        self.bindings = bindings
    }

    var readCount: Int { lock.withLock { reads } }

    func read() throws -> BrewMDMEnrollmentBinding {
        try lock.withLock {
            guard !bindings.isEmpty else { throw BrewMDMEnrollmentBindingError.absent }
            reads += 1
            return bindings.removeFirst()
        }
    }

    func persist(_: BrewMDMEnrollmentBinding) throws {
        throw BrewMDMEnrollmentBindingError.persistence
    }
}

private actor CompositionKeyProvider: DeviceIdentityKeyProvider {
    private var keys: [any DeviceIdentitySigningKey]
    private(set) var loadCount = 0

    init(_ keys: [any DeviceIdentitySigningKey]) {
        self.keys = keys
    }

    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey {
        guard !keys.isEmpty else { throw DeviceIdentityError.keyCreationFailed }
        loadCount += 1
        return keys.removeFirst()
    }
}

private final class CompositionSigningKey:
    DeviceIdentitySigningKey, @unchecked Sendable
{
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }

    func sign(
        _ message: Data,
        purpose _: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}
