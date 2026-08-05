import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BrewMDMPolicy

@Suite("Policy trust store")
struct PolicyTrustStoreTests {
    @Test("one transaction atomically replaces absent with a complete record")
    func transactionReplacesAbsent() async throws {
        let store = InMemoryPolicyTrustStore()
        let state = try trustOnlyState(epoch: 1)

        let inserted = try await store.transaction { record in
            switch record {
            case .absent:
                return .replace(state, true)
            case .valid, .corrupt:
                return .noChange(false)
            }
        }
        let observed = try await store.transaction { record in
            .noChange(record)
        }

        #expect(inserted)
        #expect(observed == .valid(state))
    }

    @Test("concurrent transactions are linearizable and re-read inside the mutation")
    func transactionsAreLinearizable() async throws {
        let store = InMemoryPolicyTrustStore()
        let state = try trustOnlyState(epoch: 1)

        async let first = insertIfAbsent(state, in: store)
        async let second = insertIfAbsent(state, in: store)
        let results = try await [first, second]

        #expect(results.filter { $0 }.count == 1)
        #expect(results.filter { !$0 }.count == 1)
    }

    @Test("corrupt is distinct from absent and cannot be overwritten by an absent-only mutation")
    func corruptIsDistinctFromAbsent() async throws {
        let store = InMemoryPolicyTrustStore(corruptRecordForTesting: Data([0x00, 0xFF]))
        let state = try trustOnlyState(epoch: 1)

        let inserted = try await insertIfAbsent(state, in: store)
        let observed = try await store.transaction { record in .noChange(record) }

        #expect(!inserted)
        #expect(observed == .corrupt)
    }

    @Test("contention and persistence failures are distinct outcomes")
    func failuresRemainDistinct() async throws {
        let store = InMemoryPolicyTrustStore()
        await store.failNextTransaction(with: .contention)
        await #expect(throws: PolicyTrustStoreError.contention) {
            try await store.transaction { _ in .noChange(()) }
        }

        await store.failNextTransaction(with: .persistenceFailure)
        await #expect(throws: PolicyTrustStoreError.persistenceFailure) {
            try await store.transaction { _ in .noChange(()) }
        }
    }

    @Test("a throwing mutation leaves the sole encoded record unchanged")
    func thrownMutationDoesNotPartiallyWrite() async throws {
        let initial = try trustOnlyState(epoch: 2)
        let store = try InMemoryPolicyTrustStore(initialState: initial)
        let before = await store.encodedRecordForTesting()

        await #expect(throws: StoreFixtureError.rejected) {
            try await store.transaction { _ -> PolicyTrustStoreMutation<Void> in
                throw StoreFixtureError.rejected
            }
        }

        #expect(await store.encodedRecordForTesting() == before)
    }

    @Test("production store persists one integrity-checked atomic record")
    func productionStorePersistsAtomicRecord() async throws {
        let fixture = try PolicyStoreDirectoryFixture()
        let initialStore = DarwinAtomicPolicyTrustStore(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let state = try trustOnlyState(epoch: 1)

        #expect(try await insertIfAbsent(state, in: initialStore))

        let restartedStore = DarwinAtomicPolicyTrustStore(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let observed = try await restartedStore.transaction { record in .noChange(record) }
        #expect(observed == .valid(state))
    }

    @Test("production store exposes integrity failure as corrupt and never absent")
    func productionStoreRejectsCorruption() async throws {
        let fixture = try PolicyStoreDirectoryFixture()
        let store = DarwinAtomicPolicyTrustStore(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let state = try trustOnlyState(epoch: 1)
        _ = try await insertIfAbsent(state, in: store)

        let recordURL = URL(fileURLWithPath: fixture.path)
            .appendingPathComponent("policy-trust-state.v2")
        var bytes = try Data(contentsOf: recordURL)
        bytes[bytes.startIndex] ^= 0xFF
        try bytes.write(to: recordURL)
        #expect(chmod(recordURL.path, S_IRUSR | S_IWUSR) == 0)

        let observed = try await store.transaction { record in .noChange(record) }
        #expect(observed == .corrupt)
        #expect(!(try await insertIfAbsent(state, in: store)))
    }

    @Test("production store serializes competing writers across store instances")
    func productionStoreSerializesCompetingWriters() async throws {
        let fixture = try PolicyStoreDirectoryFixture()
        let firstStore = DarwinAtomicPolicyTrustStore(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let secondStore = DarwinAtomicPolicyTrustStore(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let state = try trustOnlyState(epoch: 1)

        async let first = insertIfAbsent(state, in: firstStore)
        async let second = insertIfAbsent(state, in: secondStore)
        let results = try await [first, second]

        #expect(results.filter { $0 }.count == 1)
        #expect(results.filter { !$0 }.count == 1)
    }
}

private func insertIfAbsent(
    _ state: VerifiedPolicyState,
    in store: some PolicyTrustStore
) async throws -> Bool {
    try await store.transaction { record in
        switch record {
        case .absent:
            .replace(state, true)
        case .valid, .corrupt:
            .noChange(false)
        }
    }
}

private final class PolicyStoreDirectoryFixture: @unchecked Sendable {
    let path: String

    init() throws {
        path = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-policy-store-\(UUID().uuidString)", directoryHint: .isDirectory)
            .path
        try FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: false
        )
        guard chown(path, geteuid(), getegid()) == 0,
              chmod(path, S_IRWXU) == 0
        else {
            throw StoreFixtureError.setup
        }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private func trustOnlyState(epoch: UInt64) throws -> VerifiedPolicyState {
    let key = P256.Signing.PrivateKey()
    let root = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
    return try VerifiedPolicyStateCodec.makeTrustOnly(
        pinnedTrust: PolicyPinnedTrustV2(
            instanceId: "11111111-1111-4111-8111-111111111111",
            deviceId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            policyKeyEpoch: epoch,
            policyRootPublicKey: root,
            policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(root)
        )
    )
}

private enum StoreFixtureError: Error {
    case rejected
    case setup
}
