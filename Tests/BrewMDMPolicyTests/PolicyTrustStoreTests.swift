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

    @Test("the open default launch guard follows the stored trust record")
    func openDefaultLaunchGuardFollowsStoredRecord() async throws {
        let fixture = try PolicyStoreDirectoryFixture()
        let store = DarwinAtomicPolicyTrustStore(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let state = try trustOnlyState(epoch: 1)
        #expect(try await insertIfAbsent(state, in: store))
        let authority = PolicyBootstrapAuthority(
            instanceId: state.pinnedTrust.instanceId,
            deviceId: state.pinnedTrust.deviceId,
            activeDeviceKeyFingerprint: state.pinnedTrust.policyRootFingerprint,
            deviceAuthorityVersion: 1,
            canonicalOrigin: "https://control.brewmdm.example",
            expectedPolicyKeyEpoch: 1
        )

        let context = try await PolicyTrustManager(store: store)
            .openDefaultEnforcementContext(authority: authority)

        #expect(try context.launchGuard.withCurrentPolicy { $0.instanceId } == state.pinnedTrust.instanceId)

        let other = try trustOnlyState(epoch: 1)
        _ = try await store.transaction { _ in .replace(other, ()) }
        #expect(throws: PolicyLaunchGuard.Refusal.unavailable) {
            try context.launchGuard.withCurrentPolicy { $0.instanceId }
        }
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

    @Test("a directory sync failure after publish reports the committed replacement")
    func postPublishDirectorySyncFailureReportsCommit() async throws {
        let fixture = try PolicyStoreDirectoryFixture()
        let initial = try trustOnlyState(epoch: 1)
        let successor = try trustOnlyState(epoch: 2)
        let initialStore = fixture.store()
        #expect(try await insertIfAbsent(initial, in: initialStore))
        let syncCalls = CallCounter()
        let store = fixture.store(systemCalls: .init(
            read: { Darwin.read($0, $1, $2) },
            fsync: { descriptor in
                if syncCalls.next() == 3 {
                    errno = EIO
                    return -1
                }
                return Darwin.fsync(descriptor)
            },
            rename: {
                Darwin.renameat(
                    $0,
                    ".policy-trust-state.v2.tmp",
                    $1,
                    "policy-trust-state.v2"
                )
            }
        ))

        try await replace(successor, in: store)

        let observed = try await initialStore.transaction { .noChange($0) }
        #expect(observed == .valid(successor))
        #expect(syncCalls.value == 3)
    }

    @Test("a staging directory sync failure preserves the exact previous record")
    func stagingDirectorySyncFailurePreservesPreviousBytes() async throws {
        let fixture = try PolicyStoreDirectoryFixture()
        let initial = try trustOnlyState(epoch: 1)
        let successor = try trustOnlyState(epoch: 2)
        let initialStore = fixture.store()
        #expect(try await insertIfAbsent(initial, in: initialStore))
        let before = try Data(contentsOf: fixture.recordURL)
        let syncCalls = CallCounter()
        let store = fixture.store(systemCalls: .init(
            read: { Darwin.read($0, $1, $2) },
            fsync: { descriptor in
                if syncCalls.next() == 2 {
                    errno = EIO
                    return -1
                }
                return Darwin.fsync(descriptor)
            },
            rename: {
                Darwin.renameat(
                    $0,
                    ".policy-trust-state.v2.tmp",
                    $1,
                    "policy-trust-state.v2"
                )
            }
        ))

        await #expect(throws: PolicyTrustStoreError.persistenceFailure) {
            try await replace(successor, in: store)
        }

        #expect(try Data(contentsOf: fixture.recordURL) == before)
    }

    @Test("a replacement readback failure preserves the exact previous record")
    func replacementReadbackFailurePreservesPreviousBytes() async throws {
        let fixture = try PolicyStoreDirectoryFixture()
        let initial = try trustOnlyState(epoch: 1)
        let successor = try trustOnlyState(epoch: 2)
        let initialStore = fixture.store()
        #expect(try await insertIfAbsent(initial, in: initialStore))
        let before = try Data(contentsOf: fixture.recordURL)
        let readCalls = CallCounter()
        let store = fixture.store(systemCalls: .init(
            read: { descriptor, buffer, count in
                if readCalls.next() == 3 {
                    errno = EIO
                    return -1
                }
                return Darwin.read(descriptor, buffer, count)
            },
            fsync: { Darwin.fsync($0) },
            rename: {
                Darwin.renameat(
                    $0,
                    ".policy-trust-state.v2.tmp",
                    $1,
                    "policy-trust-state.v2"
                )
            }
        ))

        await #expect(throws: PolicyTrustStoreError.persistenceFailure) {
            try await replace(successor, in: store)
        }

        #expect(try Data(contentsOf: fixture.recordURL) == before)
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

private func replace(
    _ state: VerifiedPolicyState,
    in store: some PolicyTrustStore
) async throws {
    try await store.transaction { _ in .replace(state, ()) }
}

final class PolicyStoreDirectoryFixture: @unchecked Sendable {
    let path: String
    var recordURL: URL {
        URL(fileURLWithPath: path).appendingPathComponent("policy-trust-state.v2")
    }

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

    func store(
        systemCalls: DarwinAtomicPolicyTrustStoreSystemCalls = .live
    ) -> DarwinAtomicPolicyTrustStore {
        DarwinAtomicPolicyTrustStore(
            testDirectory: path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            systemCalls: systemCalls
        )
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }

    var value: Int {
        lock.withLock { count }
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
