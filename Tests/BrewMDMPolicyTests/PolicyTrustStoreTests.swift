import BrewMDMProtocol
import CryptoKit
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
}

private func insertIfAbsent(
    _ state: VerifiedPolicyState,
    in store: InMemoryPolicyTrustStore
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

private func trustOnlyState(epoch: UInt64) throws -> VerifiedPolicyState {
    let key = P256.Signing.PrivateKey()
    let root = EffectivePolicyProtocolV1.encodeCanonicalBase64URL(key.publicKey.x963Representation)
    return try VerifiedPolicyStateCodec.makeTrustOnly(
        pinnedTrust: PolicyPinnedTrustV1(
            organizationId: "11111111-1111-4111-8111-111111111111",
            deviceId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            policyKeyEpoch: epoch,
            policyRootPublicKey: root,
            policyRootFingerprint: try EffectivePolicyProtocolV1.keyFingerprint(root)
        )
    )
}

private enum StoreFixtureError: Error {
    case rejected
}
