import BrewMDMReportingTransport
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon

@Suite("binding-scoped device sessions")
struct BrewMDMBindingScopedSessionTests {
    @Test("a warm credential is not usable for another signed binding at the same origin")
    func sameOriginRebindRefusesWarmCredential() async throws {
        let scratch = try LegacyV2EnrollmentDirectoryFixture()
        let signingKey = SigningKeyFixture()
        try await publish(binding(signingKey: signingKey), to: scratch.store, key: signingKey)
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: scratch.store,
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in throw CancellationError() }
        )
        try await custodian.establishSession()
        _ = try await custodian.acquireSession()
        try await replaceBinding(in: scratch, key: signingKey)

        await #expect(throws: DeviceSessionAcquisitionError.terminal) {
            _ = try await custodian.acquireSession()
        }
        #expect(!(await custodian.hasActiveSession()))
        #expect(minter.callCount == 1)
    }

    @Test("a suspended mint cannot repopulate the cache after a same-origin rebind")
    func sameOriginRebindRefusesLateMint() async throws {
        let scratch = try LegacyV2EnrollmentDirectoryFixture()
        let signingKey = SigningKeyFixture()
        try await publish(binding(signingKey: signingKey), to: scratch.store, key: signingKey)
        let fresh = try credential(0x77)
        let minter = BlockingRemintFixture(subsequentCredential: fresh)
        let starter = EnrollmentStarterFixture([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: scratch.store,
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in throw CancellationError() }
        )
        try await custodian.establishSession()
        let original = try await custodian.acquireBoundSession()
        try await custodian.verifyBindingScope(original.bindingScope)
        let cached = try await custodian.acquireSession()
        #expect(cached === original.credential)

        await custodian.invalidateSession(rejectedCredential: original.credential)
        let stale = Task { try await custodian.acquireBoundSession(for: original.bindingScope) }
        await minter.waitUntilRemintEntered()
        defer { minter.releaseRemint() }

        try await replaceBinding(in: scratch, key: signingKey)
        // No new acquisition has observed the replacement. The old mint itself
        // must see the replacement before returning to its caller.
        minter.releaseRemint()
        await #expect(throws: DeviceSessionAcquisitionError.terminal) { _ = try await stale.value }
        #expect(!(await custodian.hasActiveSession()))
        #expect(minter.callCount == 2)

        try await custodian.establishSession()
        let current = try await custodian.acquireBoundSession()
        #expect(current.origin == original.origin)
        #expect(current.bindingScope != original.bindingScope)
        #expect(current.credential === fresh)

        await #expect(throws: DeviceSessionAcquisitionError.terminal) {
            try await custodian.verifyBindingScope(original.bindingScope)
        }
        let stillCurrent = try await custodian.acquireBoundSession(for: current.bindingScope)
        #expect(stillCurrent.credential === fresh)
        #expect(minter.callCount == 3)
        #expect(starter.beginCount == 0)
    }

    @Test("an open notice view closes and discards a late response after the binding changes")
    func noticeViewRefusesLateResponseAfterRebind() async throws {
        let scratch = try LegacyV2EnrollmentDirectoryFixture()
        let signingKey = SigningKeyFixture()
        try await publish(binding(signingKey: signingKey), to: scratch.store, key: signingKey)
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: scratch.store,
            sessionMinter: SessionMinterFixture(credential: try credential(0x55)),
            statusUpdater: StatusUpdaterFixture()
        )
        try await custodian.establishSession()
        let owner = UUID()
        let viewOpen = Mutex(true)
        let received = Mutex<[String]>([])
        let scope = try await custodian.claimNoticeView(
            owner: owner, isLive: { viewOpen.withLock { $0 } },
            invalidate: { viewOpen.withLock { $0 = false } }
        )
        try await custodian.publishNoticeResult(owner: owner, scope: scope) {
            received.withLock { $0.append("First notice") }
        }
        try await replaceBinding(in: scratch, key: signingKey)

        await #expect(throws: DeviceSessionAcquisitionError.terminal) {
            try await custodian.publishNoticeResult(owner: owner, scope: scope) {
                received.withLock { $0.append("Late notice") }
            }
        }
        #expect(viewOpen.withLock { !$0 })
        #expect(received.withLock { $0 } == ["First notice"])
    }

    private func replaceBinding(in scratch: LegacyV2EnrollmentDirectoryFixture, key: SigningKeyFixture) async throws {
        // Both versions pass the real store's checks, with the same key and
        // origin but different devices. Only the test's scratch file is removed.
        let replacement = try await binding(
            signingKey: key, deviceIdentifier: "11111111-1111-4111-8111-111111111111"
        )
        try FileManager.default.removeItem(at: scratch.v4URL)
        try await publish(replacement, to: scratch.store, key: key)
    }

    private func publish(
        _ binding: BrewMDMEnrollmentBinding,
        to store: DarwinBrewMDMEnrollmentBindingStore,
        key: SigningKeyFixture
    ) async throws {
        let publicKey = try await key.publicKeyX963()
        let signature = try await key.sign(
            store.signingMessage(for: binding), purpose: .deviceEnrollmentCommitmentV1
        )
        try store.persist(binding, signature: signature, verifyingWith: publicKey)
    }
}
