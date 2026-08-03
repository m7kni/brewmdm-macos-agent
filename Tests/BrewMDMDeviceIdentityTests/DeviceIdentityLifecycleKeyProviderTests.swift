import CryptoKit
import Dispatch
import Foundation
import Security
import Testing
@testable import BrewMDMDeviceIdentity

@Test("preparing recovers a crash before staged key creation")
func preparingRecoversCrashBeforeStagedKeyCreation() throws {
    let operationID = UUID()
    let keyStore = LifecycleTestKeyStore()
    let recordStore = LifecycleTestRecordStore()
    let active = try keyStore.createSigningKey(
        backing: .softwareKeychain,
        locator: "signing-key"
    )
    let activePointer = try DeviceIdentityKeyPointer(
        backing: .softwareKeychain,
        locator: "signing-key",
        signingKey: active
    )
    try recordStore.replaceActivePointer(expected: nil, with: activePointer)
    let interrupted = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { false },
        keyStore: keyStore,
        recordStore: recordStore,
        interruption: { checkpoint in
            if checkpoint == .preparingPersisted {
                throw LifecycleTestInterruption.injected
            }
        }
    )

    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try interrupted.stage(operationID: operationID, kind: .rotation)
    }
    #expect(recordStore.lifecycleState?.phase == .preparing)
    #expect(keyStore.keyCount == 1)

    let recovered = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { false },
        keyStore: keyStore,
        recordStore: recordStore
    )
    let result = try recovered.recover()

    #expect(result.phase == .staged)
    #expect(result.operationID == operationID)
    #expect(result.kind == .rotation)
    #expect(result.activeSigningKey != nil)
    #expect(result.stagedSigningKey != nil)
    #expect(keyStore.keyCount == 2)
}

@Test(
    "staging recovers every preparing boundary with the same deterministic key",
    arguments: [
        DeviceIdentityLifecycleCheckpoint.preparingPersisted,
        .stagedKeyCreated,
        .stagedKeyVerified,
        .stagedPersisted,
    ]
)
func stagingRecoversEveryPreparingBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    let interruption = OneShotLifecycleInterruption(checkpoint: checkpoint)
    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).stage(
            operationID: operationID,
            kind: .rotation
        )
    }

    let stateBeforeRecovery = try #require(fixture.recordStore.lifecycleState)
    #expect(
        stateBeforeRecovery.stagedPointer.locator
            == "lifecycle.rotation.\(operationID.uuidString.lowercased()).software-keychain"
    )
    let existingStaged = try fixture.keyStore.loadSigningKey(
        backing: stateBeforeRecovery.stagedPointer.backing,
        locator: stateBeforeRecovery.stagedPointer.locator
    )
    let existingPublicKey = try existingStaged?.publicKeyX963()
    let recovered = try fixture.provider().recover()

    #expect(recovered.phase == .staged)
    if let existingPublicKey {
        #expect(try recovered.stagedSigningKey?.publicKeyX963() == existingPublicKey)
    }
    #expect(fixture.keyStore.keyCount == 2)
}

@Test("rotation preparing fails closed if the old active key disappears")
func rotationPreparingFailsClosedWhenOldActiveKeyDisappears() throws {
    let fixture = try LifecycleTestFixture()
    let interruption = OneShotLifecycleInterruption(checkpoint: .preparingPersisted)
    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).stage(
            operationID: UUID(),
            kind: .rotation
        )
    }
    let old = try #require(fixture.recordStore.activePointer)
    _ = try fixture.keyStore.deleteSigningKey(backing: old.backing, locator: old.locator)

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try fixture.provider().recover()
    }
    #expect(fixture.recordStore.lifecycleState?.phase == .preparing)
    #expect(fixture.keyStore.keyCount == 0)
}

@Test(
    "promotion recovers every durable interruption boundary",
    arguments: [
        DeviceIdentityLifecycleCheckpoint.serverCommittedPersisted,
        .activePointerUpdated,
        .promotedKeyVerified,
        .promotingPersisted,
        .oldKeyDeleted,
        .lifecycleStateRemoved,
    ]
)
func promotionRecoversEveryDurableInterruptionBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    let provider = fixture.provider()
    let staged = try provider.stage(operationID: operationID, kind: .rotation)
    let stagedPublicKey = try #require(staged.stagedSigningKey).publicKeyX963()
    let interruption = OneShotLifecycleInterruption(checkpoint: checkpoint)
    let interrupted = fixture.provider(interruption: interruption.call)

    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try interrupted.record(
            evidence: .serverCommitted,
            operationID: operationID,
            kind: .rotation
        )
    }

    let recovered = try fixture.provider().recover()
    let active = try #require(recovered.activeSigningKey)
    #expect(recovered.phase == nil)
    #expect(try active.publicKeyX963() == stagedPublicKey)
    #expect(fixture.recordStore.lifecycleState == nil)
    #expect(fixture.keyStore.keyCount == 1)
}

@Test("old-key success abandons staged custody only before commit evidence")
func oldKeySuccessAbandonsOnlyBeforeCommitEvidence() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    let provider = fixture.provider()
    let staged = try provider.stage(operationID: operationID, kind: .rotation)
    let activePublicKey = try #require(staged.activeSigningKey).publicKeyX963()

    let result = try provider.record(
        evidence: .oldKeyAuthenticated,
        operationID: operationID,
        kind: .rotation
    )

    #expect(result.phase == nil)
    #expect(try #require(result.activeSigningKey).publicKeyX963() == activePublicKey)
    #expect(fixture.recordStore.lifecycleState == nil)
    #expect(fixture.keyStore.keyCount == 1)
}

@Test(
    "non-commit discard recovers every durable boundary without deleting active custody",
    arguments: [
        DeviceIdentityLifecycleCheckpoint.discardingPersisted,
        .discardedKeyDeleted,
        .lifecycleStateRemoved,
    ]
)
func nonCommitDiscardRecoversEveryDurableBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    let staged = try fixture.provider().stage(
        operationID: operationID,
        kind: .rotation
    )
    let activePublicKey = try #require(staged.activeSigningKey).publicKeyX963()
    let stagedPublicKey = try #require(staged.stagedSigningKey).publicKeyX963()
    let interruption = OneShotLifecycleInterruption(checkpoint: checkpoint)

    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).record(
            evidence: .oldKeyAuthenticated,
            operationID: operationID,
            kind: .rotation
        )
    }

    let recovered = try fixture.provider().recover()
    #expect(recovered.phase == nil)
    #expect(try #require(recovered.activeSigningKey).publicKeyX963() == activePublicKey)
    #expect(try recovered.activeSigningKey?.publicKeyX963() != stagedPublicKey)
    #expect(fixture.recordStore.lifecycleState == nil)
    #expect(fixture.keyStore.keyCount == 1)
}

@Test("non-commit staged deletion failure remains durably resumable")
func nonCommitStagedDeletionFailureRemainsResumable() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    let staged = try fixture.provider().stage(
        operationID: operationID,
        kind: .rotation
    )
    let activePublicKey = try #require(staged.activeSigningKey).publicKeyX963()
    fixture.keyStore.deleteFailure = .injected

    #expect(throws: LifecycleTestKeyStoreError.injected) {
        _ = try fixture.provider().record(
            evidence: .oldKeyAuthenticated,
            operationID: operationID,
            kind: .rotation
        )
    }
    #expect(fixture.recordStore.lifecycleState?.phase == .discarding)
    #expect(fixture.keyStore.keyCount == 2)
    fixture.keyStore.deleteFailure = nil

    let recovered = try fixture.provider().recover()
    #expect(recovered.phase == nil)
    #expect(try #require(recovered.activeSigningKey).publicKeyX963() == activePublicKey)
    #expect(fixture.keyStore.keyCount == 1)
}

@Test("old-key success cannot roll back durable server commitment")
func oldKeySuccessCannotRollBackServerCommitment() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    let provider = fixture.provider(
        interruption: OneShotLifecycleInterruption(
            checkpoint: .serverCommittedPersisted
        ).call
    )
    _ = try fixture.provider().stage(operationID: operationID, kind: .rotation)
    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try provider.record(
            evidence: .serverCommitted,
            operationID: operationID,
            kind: .rotation
        )
    }

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try fixture.provider().record(
            evidence: .oldKeyAuthenticated,
            operationID: operationID,
            kind: .rotation
        )
    }
    #expect(fixture.recordStore.lifecycleState?.phase == .serverCommitted)
    #expect(fixture.keyStore.keyCount == 2)
}

@Test("rotation cannot promote if old custody disappears before pointer update")
func rotationCannotPromoteWhenOldCustodyDisappearsBeforePointerUpdate() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    _ = try fixture.provider().stage(operationID: operationID, kind: .rotation)
    let interruption = OneShotLifecycleInterruption(
        checkpoint: .serverCommittedPersisted
    )
    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).record(
            evidence: .serverCommitted,
            operationID: operationID,
            kind: .rotation
        )
    }
    let state = try #require(fixture.recordStore.lifecycleState)
    let old = try #require(state.activePointer)
    _ = try fixture.keyStore.deleteSigningKey(backing: old.backing, locator: old.locator)

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try fixture.provider().recover()
    }
    #expect(fixture.recordStore.activePointer == old)
    #expect(fixture.recordStore.lifecycleState?.phase == .serverCommitted)
    #expect(fixture.keyStore.keyCount == 1)
}

@Test("completed lifecycle operation ID cannot alias active custody on reuse")
func completedOperationIDCannotAliasActiveCustody() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    _ = try fixture.provider().stage(operationID: operationID, kind: .rotation)
    _ = try fixture.provider().record(
        evidence: .serverCommitted,
        operationID: operationID,
        kind: .rotation
    )
    let active = try #require(fixture.recordStore.activePointer)
    let activePublicKey = try #require(
        try fixture.keyStore.loadSigningKey(
            backing: active.backing,
            locator: active.locator
        )
    ).publicKeyX963()

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try fixture.provider().stage(operationID: operationID, kind: .rotation)
    }
    #expect(fixture.recordStore.lifecycleState == nil)
    #expect(fixture.recordStore.activePointer == active)
    #expect(fixture.keyStore.keyCount == 1)
    #expect(
        try fixture.keyStore.loadSigningKey(
            backing: active.backing,
            locator: active.locator
        )?.publicKeyX963() == activePublicKey
    )
}

@Test("missing staged material fails closed without deleting the active key")
func missingStagedMaterialFailsClosedWithoutDeletingActiveKey() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    let provider = fixture.provider()
    let staged = try provider.stage(operationID: operationID, kind: .rotation)
    let stagedKey = try #require(staged.stagedSigningKey)
    let state = try #require(fixture.recordStore.lifecycleState)
    _ = try fixture.keyStore.deleteSigningKey(
        backing: state.stagedPointer.backing,
        locator: state.stagedPointer.locator
    )

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try provider.record(
            evidence: .serverCommitted,
            operationID: operationID,
            kind: .rotation
        )
    }
    #expect(fixture.recordStore.activePointer == state.activePointer)
    #expect(fixture.keyStore.keyCount == 1)
    _ = stagedKey
}

@Test("cleanup failure persists cleanup-required and later treats an absent old key as success")
func cleanupFailurePersistsAndAbsentOldKeyRecovers() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    _ = try fixture.provider().stage(operationID: operationID, kind: .rotation)
    fixture.keyStore.deleteFailure = .injected

    #expect(throws: LifecycleTestKeyStoreError.injected) {
        _ = try fixture.provider().record(
            evidence: .stagedKeyAuthenticated,
            operationID: operationID,
            kind: .rotation
        )
    }
    #expect(fixture.recordStore.lifecycleState?.phase == .cleanupRequired)
    let old = try #require(fixture.recordStore.lifecycleState?.activePointer)
    fixture.keyStore.deleteFailure = nil
    _ = try fixture.keyStore.deleteSigningKey(backing: old.backing, locator: old.locator)

    let recovered = try fixture.provider().recover()

    #expect(recovered.phase == nil)
    #expect(fixture.recordStore.lifecycleState == nil)
    #expect(fixture.keyStore.keyCount == 1)
}

@Test("cleanup-required persistence is itself an interruption-safe boundary")
func cleanupRequiredPersistenceIsInterruptionSafe() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    _ = try fixture.provider().stage(operationID: operationID, kind: .rotation)
    fixture.keyStore.deleteFailure = .injected
    let interruption = OneShotLifecycleInterruption(
        checkpoint: .cleanupRequiredPersisted
    )

    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).record(
            evidence: .serverCommitted,
            operationID: operationID,
            kind: .rotation
        )
    }
    #expect(fixture.recordStore.lifecycleState?.phase == .cleanupRequired)
    fixture.keyStore.deleteFailure = nil

    let recovered = try fixture.provider().recover()
    #expect(recovered.phase == nil)
    #expect(fixture.keyStore.keyCount == 1)
}

@Test("staged fingerprint mismatch fails closed without deleting either key")
func stagedFingerprintMismatchFailsClosedWithoutDeletion() throws {
    let fixture = try LifecycleTestFixture()
    _ = try fixture.provider().stage(operationID: UUID(), kind: .rotation)
    var state = try #require(fixture.recordStore.lifecycleState)
    state.stagedPointer = try DeviceIdentityKeyPointer(
        backing: .softwareKeychain,
        locator: state.stagedPointer.locator,
        signingKey: LifecycleTestSigningKey(backing: .softwareKeychain)
    )
    fixture.recordStore.lifecycleState = state

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try fixture.provider().recover()
    }
    #expect(fixture.recordStore.activePointer == state.activePointer)
    #expect(fixture.keyStore.keyCount == 2)
}

@Test("re-enrollment without usable active custody selects the strongest available backing")
func reEnrollmentWithoutUsableActiveCustodySelectsStrongestBacking() throws {
    let fixture = try LifecycleTestFixture()
    let old = try #require(fixture.recordStore.activePointer)
    _ = try fixture.keyStore.deleteSigningKey(backing: old.backing, locator: old.locator)
    let provider = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { true },
        keyStore: fixture.keyStore,
        recordStore: fixture.recordStore
    )

    let result = try provider.stage(operationID: UUID(), kind: .reEnrollment)

    #expect(result.phase == .staged)
    #expect(result.activeSigningKey == nil)
    #expect(result.stagedSigningKey?.backing == .secureEnclave)
}

@Test("re-enrollment treats an unloadable active key as unusable custody")
func reEnrollmentTreatsUnloadableActiveKeyAsUnusableCustody() throws {
    let fixture = try LifecycleTestFixture()
    fixture.keyStore.unavailableLocators.insert("signing-key")
    let provider = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { true },
        keyStore: fixture.keyStore,
        recordStore: fixture.recordStore
    )

    let result = try provider.stage(operationID: UUID(), kind: .reEnrollment)

    #expect(result.phase == .staged)
    #expect(result.activeSigningKey == nil)
    #expect(result.stagedSigningKey?.backing == .secureEnclave)
    #expect(fixture.keyStore.keyCount == 2)
}

@Test("re-enrollment with usable software custody stays in software Keychain")
func reEnrollmentWithUsableSoftwareCustodyKeepsBacking() throws {
    let fixture = try LifecycleTestFixture()
    let provider = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { true },
        keyStore: fixture.keyStore,
        recordStore: fixture.recordStore
    )

    let result = try provider.stage(operationID: UUID(), kind: .reEnrollment)

    #expect(result.stagedSigningKey?.backing == .softwareKeychain)
}

@Test("non-deterministic active locator fails closed before staging")
func nonDeterministicActiveLocatorFailsClosedBeforeStaging() throws {
    let keyStore = LifecycleTestKeyStore()
    let recordStore = LifecycleTestRecordStore()
    let key = try keyStore.createSigningKey(
        backing: .softwareKeychain,
        locator: "tenant-or-user-derived-locator"
    )
    try recordStore.replaceActivePointer(
        expected: nil,
        with:
        DeviceIdentityKeyPointer(
            backing: .softwareKeychain,
            locator: "tenant-or-user-derived-locator",
            signingKey: key
        )
    )
    let provider = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { false },
        keyStore: keyStore,
        recordStore: recordStore
    )

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try provider.stage(operationID: UUID(), kind: .reEnrollment)
    }
    #expect(recordStore.lifecycleState == nil)
    #expect(keyStore.keyCount == 1)
}

@Test("mismatched operation evidence fails closed without changing custody")
func mismatchedOperationEvidenceFailsClosed() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    _ = try fixture.provider().stage(operationID: operationID, kind: .rotation)
    let state = fixture.recordStore.lifecycleState

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try fixture.provider().record(
            evidence: .serverCommitted,
            operationID: UUID(),
            kind: .rotation
        )
    }
    #expect(fixture.recordStore.lifecycleState == state)
    #expect(fixture.recordStore.activePointer == state?.activePointer)
    #expect(fixture.keyStore.keyCount == 2)
}

@Test("server conflict never advances preparing custody or creates material")
func serverConflictDoesNotAdvancePreparingCustody() throws {
    let fixture = try LifecycleTestFixture()
    let operationID = UUID()
    let interruption = OneShotLifecycleInterruption(checkpoint: .preparingPersisted)
    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).stage(
            operationID: operationID,
            kind: .rotation
        )
    }

    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        _ = try fixture.provider().record(
            evidence: .conflict,
            operationID: operationID,
            kind: .rotation
        )
    }
    #expect(fixture.recordStore.lifecycleState?.phase == .preparing)
    #expect(fixture.keyStore.keyCount == 1)
}

@Test("software Keychain lifecycle survives native reload, promotion, and cleanup")
func softwareKeychainLifecycleSurvivesNativeReloadAndPromotion() throws {
    try exerciseNativeLifecycle(backing: .softwareKeychain)
}

@Test(
    "Secure Enclave lifecycle survives native reload, promotion, and cleanup",
    .enabled(if: SecureEnclave.isAvailable)
)
func secureEnclaveLifecycleSurvivesNativeReloadAndPromotion() throws {
    try exerciseNativeLifecycle(backing: .secureEnclave)
}

@Test(
    "software Keychain staging recovers every native durable boundary",
    arguments: [
        DeviceIdentityLifecycleCheckpoint.preparingPersisted,
        .stagedKeyCreated,
        .stagedKeyVerified,
        .stagedPersisted,
    ]
)
func softwareKeychainStagingRecoversEveryNativeBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    try exerciseNativeStagingInterruption(
        backing: .softwareKeychain,
        checkpoint: checkpoint
    )
}

@Test(
    "Secure Enclave staging recovers every native durable boundary",
    .enabled(if: SecureEnclave.isAvailable),
    arguments: [
        DeviceIdentityLifecycleCheckpoint.preparingPersisted,
        .stagedKeyCreated,
        .stagedKeyVerified,
        .stagedPersisted,
    ]
)
func secureEnclaveStagingRecoversEveryNativeBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    try exerciseNativeStagingInterruption(
        backing: .secureEnclave,
        checkpoint: checkpoint
    )
}

@Test(
    "software Keychain promotion recovers every native durable boundary",
    arguments: [
        DeviceIdentityLifecycleCheckpoint.serverCommittedPersisted,
        .activePointerUpdated,
        .promotedKeyVerified,
        .promotingPersisted,
        .oldKeyDeleted,
        .lifecycleStateRemoved,
    ]
)
func softwareKeychainPromotionRecoversEveryNativeBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    try exerciseNativePromotionInterruption(
        backing: .softwareKeychain,
        checkpoint: checkpoint
    )
}

@Test(
    "Secure Enclave promotion recovers every native durable boundary",
    .enabled(if: SecureEnclave.isAvailable),
    arguments: [
        DeviceIdentityLifecycleCheckpoint.serverCommittedPersisted,
        .activePointerUpdated,
        .promotedKeyVerified,
        .promotingPersisted,
        .oldKeyDeleted,
        .lifecycleStateRemoved,
    ]
)
func secureEnclavePromotionRecoversEveryNativeBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    try exerciseNativePromotionInterruption(
        backing: .secureEnclave,
        checkpoint: checkpoint
    )
}

@Test(
    "software Keychain discard recovers every native durable boundary",
    arguments: [
        DeviceIdentityLifecycleCheckpoint.discardingPersisted,
        .discardedKeyDeleted,
        .lifecycleStateRemoved,
    ]
)
func softwareKeychainDiscardRecoversEveryNativeBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    try exerciseNativeDiscardInterruption(
        backing: .softwareKeychain,
        checkpoint: checkpoint
    )
}

@Test(
    "Secure Enclave discard recovers every native durable boundary",
    .enabled(if: SecureEnclave.isAvailable),
    arguments: [
        DeviceIdentityLifecycleCheckpoint.discardingPersisted,
        .discardedKeyDeleted,
        .lifecycleStateRemoved,
    ]
)
func secureEnclaveDiscardRecoversEveryNativeBoundary(
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    try exerciseNativeDiscardInterruption(
        backing: .secureEnclave,
        checkpoint: checkpoint
    )
}

@Test("software Keychain cleanup-required persists across native interruption")
func softwareKeychainCleanupRequiredPersistsAcrossNativeInterruption() throws {
    try exerciseNativeCleanupRequiredInterruption(backing: .softwareKeychain)
}

@Test(
    "Secure Enclave cleanup-required persists across native interruption",
    .enabled(if: SecureEnclave.isAvailable)
)
func secureEnclaveCleanupRequiredPersistsAcrossNativeInterruption() throws {
    try exerciseNativeCleanupRequiredInterruption(backing: .secureEnclave)
}

@Test("software Keychain discard deletion failure resumes natively")
func softwareKeychainDiscardDeletionFailureResumesNatively() throws {
    try exerciseNativeDiscardDeletionFailure(backing: .softwareKeychain)
}

@Test(
    "Secure Enclave discard deletion failure resumes natively",
    .enabled(if: SecureEnclave.isAvailable)
)
func secureEnclaveDiscardDeletionFailureResumesNatively() throws {
    try exerciseNativeDiscardDeletionFailure(backing: .secureEnclave)
}

@Test("production lifecycle records and keys survive provider reconstruction")
func productionLifecycleSurvivesProviderReconstruction() throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let namespace = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    let operationID = UUID()
    defer { deleteProductionLifecycleTestRecords(namespace: namespace, operationID: operationID) }
    let first = DeviceIdentityLifecycleKeyProvider(keychainNamespace: namespace)
    let active = try first.loadOrCreateActiveSigningKey()
    let activePublicKey = try active.publicKeyX963()
    let staged = try first.stage(operationID: operationID, kind: .rotation)
    let stagedPublicKey = try #require(staged.stagedSigningKey).publicKeyX963()

    let reconstructed = DeviceIdentityLifecycleKeyProvider(keychainNamespace: namespace)
    let recovered = try reconstructed.recover()
    #expect(recovered.phase == .staged)
    #expect(try #require(recovered.activeSigningKey).publicKeyX963() == activePublicKey)
    #expect(try #require(recovered.stagedSigningKey).publicKeyX963() == stagedPublicKey)

    _ = try reconstructed.record(
        evidence: .serverCommitted,
        operationID: operationID,
        kind: .rotation
    )
    let final = try DeviceIdentityLifecycleKeyProvider(
        keychainNamespace: namespace
    ).loadOrCreateActiveSigningKey()
    #expect(try final.publicKeyX963() == stagedPublicKey)
}

@Test("durable lifecycle creation cannot overwrite an existing operation")
func durableLifecycleCreationCannotOverwriteExistingOperation() throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let namespace = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    defer { deleteLifecycleRecordService(namespace: namespace) }
    let store = KeychainDeviceIdentityLifecycleRecordStore(
        service: namespace + ".lifecycle-state"
    )
    let key = LifecycleTestSigningKey(backing: .softwareKeychain)
    let pointer = try DeviceIdentityKeyPointer(
        backing: .softwareKeychain,
        locator: "signing-key",
        signingKey: key
    )
    let firstOperationID = UUID()
    let competingOperationID = UUID()
    let first = DeviceIdentityLifecycleState(
        operationID: firstOperationID,
        kind: .rotation,
        phase: .preparing,
        activePointer: pointer,
        stagedPointer: DeviceIdentityKeyPointer(
            backing: .softwareKeychain,
            locator: DeviceIdentityLifecycleState.stagedLocator(
                operationID: firstOperationID,
                kind: .rotation,
                backing: .softwareKeychain
            ),
            publicKeyFingerprint: Data()
        )
    )
    let competing = DeviceIdentityLifecycleState(
        operationID: competingOperationID,
        kind: .rotation,
        phase: .preparing,
        activePointer: pointer,
        stagedPointer: DeviceIdentityKeyPointer(
            backing: .softwareKeychain,
            locator: DeviceIdentityLifecycleState.stagedLocator(
                operationID: competingOperationID,
                kind: .rotation,
                backing: .softwareKeychain
            ),
            publicKeyFingerprint: Data()
        )
    )

    try store.createLifecycleState(first)
    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        try store.createLifecycleState(competing)
    }
    #expect(try store.loadLifecycleState() == first)
}

@Test("stale lifecycle transitions cannot regress or recreate durable state")
func staleLifecycleTransitionsCannotRegressOrRecreateState() throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let namespace = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    defer { deleteLifecycleRecordService(namespace: namespace) }
    let store = KeychainDeviceIdentityLifecycleRecordStore(
        service: namespace + ".lifecycle-state"
    )
    let operationID = UUID()
    let key = LifecycleTestSigningKey(backing: .softwareKeychain)
    let pointer = try DeviceIdentityKeyPointer(
        backing: .softwareKeychain,
        locator: DeviceIdentityLifecycleState.stagedLocator(
            operationID: operationID,
            kind: .rotation,
            backing: .softwareKeychain
        ),
        signingKey: key
    )
    let initialActive = try DeviceIdentityKeyPointer(
        backing: .softwareKeychain,
        locator: "signing-key",
        signingKey: LifecycleTestSigningKey(backing: .softwareKeychain)
    )
    let preparing = DeviceIdentityLifecycleState(
        operationID: operationID,
        kind: .rotation,
        phase: .preparing,
        activePointer: initialActive,
        stagedPointer: DeviceIdentityKeyPointer(
            backing: .softwareKeychain,
            locator: pointer.locator,
            publicKeyFingerprint: Data()
        )
    )
    var staged = preparing
    staged.phase = .staged
    staged.stagedPointer = pointer
    var committed = staged
    committed.phase = .serverCommitted
    var regressed = staged
    regressed.phase = .preparing
    let promotedActive = pointer
    let conflictingActive = try DeviceIdentityKeyPointer(
        backing: .softwareKeychain,
        locator: "lifecycle.rotation.\(UUID().uuidString.lowercased()).software-keychain",
        signingKey: LifecycleTestSigningKey(backing: .softwareKeychain)
    )

    try store.replaceActivePointer(expected: nil, with: initialActive)
    try store.replaceActivePointer(expected: initialActive, with: promotedActive)
    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        try store.replaceActivePointer(expected: initialActive, with: conflictingActive)
    }
    #expect(try store.loadActivePointer() == promotedActive)
    try store.createLifecycleState(preparing)
    try store.replaceLifecycleState(preparing, with: staged)
    try store.replaceLifecycleState(staged, with: committed)
    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        try store.replaceLifecycleState(staged, with: regressed)
    }
    #expect(try store.loadLifecycleState() == committed)
    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        try store.replaceLifecycleState(committed, with: staged)
    }
    #expect(try store.loadLifecycleState() == committed)
    try store.removeLifecycleState(expected: committed)
    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        try store.replaceLifecycleState(committed, with: regressed)
    }
    #expect(try store.loadLifecycleState() == nil)
    #expect(throws: DeviceIdentityError.lifecycleConflict) {
        try store.createLifecycleState(committed)
    }
    #expect(try store.loadLifecycleState() == nil)
}

@Test("independent lifecycle providers serialize on the filesystem custody lock")
func independentLifecycleProvidersSerializeOnFilesystemLock() {
    let identifier = "com.brewmdm.tests.device-identity.\(UUID().uuidString).lifecycle-state"
    defer { DeviceIdentityLifecycleFileLock.removeFileIfPresent(identifier: identifier) }
    let firstLock = DeviceIdentityLifecycleFileLock(identifier: identifier)
    let secondLock = DeviceIdentityLifecycleFileLock(identifier: identifier)
    let firstEntered = DispatchSemaphore(value: 0)
    let releaseFirst = DispatchSemaphore(value: 0)
    let secondAttempting = DispatchSemaphore(value: 0)
    let secondEntered = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    let firstError = LifecycleTestErrorBox()
    let secondError = LifecycleTestErrorBox()

    group.enter()
    DispatchQueue.global().async {
        defer { group.leave() }
        do {
            try firstLock.withExclusiveAccess {
                firstEntered.signal()
                releaseFirst.wait()
            }
        } catch {
            firstError.error = error
        }
    }
    firstEntered.wait()
    group.enter()
    DispatchQueue.global().async {
        defer { group.leave() }
        secondAttempting.signal()
        do {
            _ = try secondLock.withExclusiveAccess {
                secondEntered.signal()
            }
        } catch {
            secondError.error = error
        }
    }
    secondAttempting.wait()

    #expect(secondEntered.wait(timeout: .now() + .milliseconds(200)) == .timedOut)
    releaseFirst.signal()
    #expect(group.wait(timeout: .now() + .seconds(2)) == .success)
    #expect(secondEntered.wait(timeout: .now() + .seconds(2)) == .success)
    #expect(firstError.error == nil)
    #expect(secondError.error == nil)
}

@Test("durable lifecycle state contains public custody metadata only")
func durableLifecycleStateContainsPublicMetadataOnly() throws {
    let secret = "private-key-session-claim-material-must-not-escape"
    let operationID = UUID()
    let key = SecretBearingLifecycleSigningKey(secret: secret)
    let pointer = try DeviceIdentityKeyPointer(
        backing: .softwareKeychain,
        locator: "lifecycle.rotation.\(operationID.uuidString.lowercased()).software-keychain",
        signingKey: key
    )
    let state = DeviceIdentityLifecycleState(
        operationID: operationID,
        kind: .rotation,
        phase: .staged,
        activePointer: nil,
        stagedPointer: pointer
    )

    let encoded = try JSONEncoder().encode(state)

    #expect(!String(decoding: encoded, as: UTF8.self).contains(secret))
    #expect(!String(reflecting: state).contains(secret))
}

private enum LifecycleTestInterruption: Error {
    case injected
}

private enum LifecycleTestKeyStoreError: Error {
    case injected
}

private final class LifecycleTestErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: (any Error)?

    var error: (any Error)? {
        get { lock.withLock { storedError } }
        set { lock.withLock { storedError = newValue } }
    }
}

private final class OneShotLifecycleInterruption: @unchecked Sendable {
    private let checkpoint: DeviceIdentityLifecycleCheckpoint
    private var hasFired = false

    init(checkpoint: DeviceIdentityLifecycleCheckpoint) {
        self.checkpoint = checkpoint
    }

    func call(_ current: DeviceIdentityLifecycleCheckpoint) throws {
        if current == checkpoint, !hasFired {
            hasFired = true
            throw LifecycleTestInterruption.injected
        }
    }
}

private final class LifecycleTestFixture: @unchecked Sendable {
    let keyStore = LifecycleTestKeyStore()
    let recordStore = LifecycleTestRecordStore()

    init() throws {
        let active = try keyStore.createSigningKey(
            backing: .softwareKeychain,
            locator: "signing-key"
        )
        try recordStore.replaceActivePointer(
            expected: nil,
            with:
            DeviceIdentityKeyPointer(
                backing: .softwareKeychain,
                locator: "signing-key",
                signingKey: active
            )
        )
    }

    func provider(
        interruption: @escaping @Sendable (DeviceIdentityLifecycleCheckpoint) throws -> Void = {
            _ in
        }
    ) -> DeviceIdentityLifecycleKeyProvider {
        DeviceIdentityLifecycleKeyProvider(
            secureEnclaveIsAvailable: { false },
            keyStore: keyStore,
            recordStore: recordStore,
            interruption: interruption
        )
    }
}

private final class LifecycleTestRecordStore: DeviceIdentityLifecycleRecordStore,
    @unchecked Sendable
{
    let serializationIdentifier = "test.\(UUID().uuidString)"
    var activePointer: DeviceIdentityKeyPointer?
    var lifecycleState: DeviceIdentityLifecycleState?

    deinit {
        DeviceIdentityLifecycleFileLock.removeFileIfPresent(
            identifier: serializationIdentifier
        )
    }

    func loadActivePointer() throws -> DeviceIdentityKeyPointer? {
        activePointer
    }

    func replaceActivePointer(
        expected: DeviceIdentityKeyPointer?,
        with pointer: DeviceIdentityKeyPointer
    ) throws {
        guard activePointer == expected else {
            throw DeviceIdentityError.lifecycleConflict
        }
        activePointer = pointer
    }

    func loadLifecycleState() throws -> DeviceIdentityLifecycleState? {
        lifecycleState
    }

    func replaceLifecycleState(
        _ expected: DeviceIdentityLifecycleState,
        with state: DeviceIdentityLifecycleState
    ) throws {
        guard lifecycleState == expected, expected.permitsTransition(to: state) else {
            throw DeviceIdentityError.lifecycleConflict
        }
        lifecycleState = state
    }

    func createLifecycleState(_ state: DeviceIdentityLifecycleState) throws {
        guard lifecycleState == nil, state.isValidPreparation else {
            throw DeviceIdentityError.lifecycleConflict
        }
        lifecycleState = state
    }

    func removeLifecycleState(expected: DeviceIdentityLifecycleState) throws {
        guard lifecycleState == expected else {
            throw DeviceIdentityError.lifecycleConflict
        }
        lifecycleState = nil
    }
}

private final class LifecycleTestKeyStore: DeviceIdentityLocatedKeyStore,
    @unchecked Sendable
{
    private var keys: [String: LifecycleTestSigningKey] = [:]
    var deleteFailure: LifecycleTestKeyStoreError?
    var unavailableLocators: Set<String> = []

    var keyCount: Int { keys.count }

    func loadSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> (any DeviceIdentitySigningKey)? {
        if unavailableLocators.contains(locator) {
            throw DeviceIdentityError.keyCreationFailed
        }
        return keys[key(backing: backing, locator: locator)]
    }

    func createSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> any DeviceIdentitySigningKey {
        let storageKey = key(backing: backing, locator: locator)
        if let existing = keys[storageKey] {
            return existing
        }
        let created = LifecycleTestSigningKey(backing: backing)
        keys[storageKey] = created
        return created
    }

    func deleteSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> Bool {
        if let deleteFailure {
            throw deleteFailure
        }
        return keys.removeValue(forKey: key(backing: backing, locator: locator)) != nil
    }

    private func key(backing: DeviceIdentityKeyBacking, locator: String) -> String {
        "\(backing)-\(locator)"
    }
}

private final class LifecycleTestSigningKey: DeviceIdentitySigningKey,
    @unchecked Sendable
{
    let backing: DeviceIdentityKeyBacking
    private let key = P256.Signing.PrivateKey()

    init(backing: DeviceIdentityKeyBacking) {
        self.backing = backing
    }

    func publicKeyX963() throws -> Data {
        key.publicKey.x963Representation
    }

    func sign(_ message: Data) throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

private final class SecretBearingLifecycleSigningKey: DeviceIdentitySigningKey,
    CustomStringConvertible, @unchecked Sendable
{
    let backing = DeviceIdentityKeyBacking.softwareKeychain
    private let secret: String
    private let key = P256.Signing.PrivateKey()

    init(secret: String) {
        self.secret = secret
    }

    func publicKeyX963() throws -> Data {
        key.publicKey.x963Representation
    }

    func sign(_ message: Data) throws -> Data {
        try key.signature(for: message).rawRepresentation
    }

    var description: String { secret }
}

private func deleteProductionLifecycleTestRecords(namespace: String, operationID: UUID) {
    let store = NativeDeviceIdentityLocatedKeyStore(namespace: namespace)
    let locators = [
        "signing-key",
        "lifecycle.rotation.\(operationID.uuidString.lowercased()).secure-enclave",
        "lifecycle.rotation.\(operationID.uuidString.lowercased()).software-keychain",
    ]
    for backing in [
        DeviceIdentityKeyBacking.secureEnclave,
        .softwareKeychain,
    ] {
        for locator in locators {
            _ = try? store.deleteSigningKey(backing: backing, locator: locator)
        }
    }
    deleteLifecycleRecordService(namespace: namespace)
}

private func deleteLifecycleRecordService(namespace: String) {
    let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: namespace + ".lifecycle-state",
    ]
    let status = SecItemDelete(query as CFDictionary)
    #expect(status == errSecSuccess || status == errSecItemNotFound)
    DeviceIdentityLifecycleFileLock.removeFileIfPresent(
        identifier: namespace + ".lifecycle-state"
    )
}

private func exerciseNativeLifecycle(backing: DeviceIdentityKeyBacking) throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let namespace = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    let operationID = UUID()
    defer { deleteProductionLifecycleTestRecords(namespace: namespace, operationID: operationID) }
    let keyStore = NativeDeviceIdentityLocatedKeyStore(namespace: namespace)
    let recordStore = KeychainDeviceIdentityLifecycleRecordStore(
        service: namespace + ".lifecycle-state"
    )
    let active = try keyStore.createSigningKey(backing: backing, locator: "signing-key")
    try recordStore.replaceActivePointer(
        expected: nil,
        with:
        DeviceIdentityKeyPointer(
            backing: backing,
            locator: "signing-key",
            signingKey: active
        )
    )
    let provider = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { backing == .secureEnclave },
        keyStore: keyStore,
        recordStore: recordStore
    )
    let staged = try provider.stage(operationID: operationID, kind: .rotation)
    let stagedPublicKey = try #require(staged.stagedSigningKey).publicKeyX963()

    _ = try DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { backing == .secureEnclave },
        keyStore: NativeDeviceIdentityLocatedKeyStore(namespace: namespace),
        recordStore: KeychainDeviceIdentityLifecycleRecordStore(
            service: namespace + ".lifecycle-state"
        )
    ).record(
        evidence: .serverCommitted,
        operationID: operationID,
        kind: .rotation
    )

    let final = try provider.recover()
    #expect(final.phase == nil)
    #expect(try #require(final.activeSigningKey).publicKeyX963() == stagedPublicKey)
    #expect(try keyStore.loadSigningKey(backing: backing, locator: "signing-key") == nil)
}

private func exerciseNativeStagingInterruption(
    backing: DeviceIdentityKeyBacking,
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let fixture = try NativeLifecycleTestFixture(backing: backing)
    defer { fixture.cleanup() }
    let interruption = OneShotLifecycleInterruption(checkpoint: checkpoint)

    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).stage(
            operationID: fixture.operationID,
            kind: .rotation
        )
    }
    let recovered = try fixture.provider().recover()
    let stagedKey = try #require(recovered.stagedSigningKey)
    let stagedPublicKey = try stagedKey.publicKeyX963()
    #expect(recovered.phase == .staged)
    #expect(try #require(recovered.activeSigningKey).publicKeyX963() == fixture.activePublicKey)

    _ = try fixture.provider().record(
        evidence: .oldKeyAuthenticated,
        operationID: fixture.operationID,
        kind: .rotation
    )
    #expect(try fixture.provider().loadOrCreateActiveSigningKey().publicKeyX963() == fixture.activePublicKey)
    #expect(
        try fixture.keyStore.loadSigningKey(
            backing: backing,
            locator: fixture.stagedLocator
        ) == nil
    )
    _ = stagedPublicKey
}

private func exerciseNativePromotionInterruption(
    backing: DeviceIdentityKeyBacking,
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let fixture = try NativeLifecycleTestFixture(backing: backing)
    defer { fixture.cleanup() }
    let staged = try fixture.provider().stage(
        operationID: fixture.operationID,
        kind: .rotation
    )
    let stagedPublicKey = try #require(staged.stagedSigningKey).publicKeyX963()
    let interruption = OneShotLifecycleInterruption(checkpoint: checkpoint)

    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).record(
            evidence: .serverCommitted,
            operationID: fixture.operationID,
            kind: .rotation
        )
    }
    let recovered = try fixture.provider().recover()
    #expect(recovered.phase == nil)
    #expect(try #require(recovered.activeSigningKey).publicKeyX963() == stagedPublicKey)
    #expect(
        try fixture.keyStore.loadSigningKey(
            backing: backing,
            locator: "signing-key"
        ) == nil
    )
}

private func exerciseNativeDiscardInterruption(
    backing: DeviceIdentityKeyBacking,
    checkpoint: DeviceIdentityLifecycleCheckpoint
) throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let fixture = try NativeLifecycleTestFixture(backing: backing)
    defer { fixture.cleanup() }
    _ = try fixture.provider().stage(
        operationID: fixture.operationID,
        kind: .rotation
    )
    let interruption = OneShotLifecycleInterruption(checkpoint: checkpoint)

    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try fixture.provider(interruption: interruption.call).record(
            evidence: .oldKeyAuthenticated,
            operationID: fixture.operationID,
            kind: .rotation
        )
    }
    let recovered = try fixture.provider().recover()
    #expect(recovered.phase == nil)
    #expect(try #require(recovered.activeSigningKey).publicKeyX963() == fixture.activePublicKey)
    #expect(
        try fixture.keyStore.loadSigningKey(
            backing: backing,
            locator: fixture.stagedLocator
        ) == nil
    )
    #expect(
        try fixture.keyStore.loadSigningKey(
            backing: backing,
            locator: "signing-key"
        )?.publicKeyX963() == fixture.activePublicKey
    )
}

private func exerciseNativeCleanupRequiredInterruption(
    backing: DeviceIdentityKeyBacking
) throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let fixture = try NativeLifecycleTestFixture(backing: backing)
    defer { fixture.cleanup() }
    let failingStore = OneShotDeleteFailingLocatedKeyStore(
        base: fixture.keyStore,
        failingLocator: "signing-key"
    )
    let staged = try fixture.provider().stage(
        operationID: fixture.operationID,
        kind: .rotation
    )
    let stagedPublicKey = try #require(staged.stagedSigningKey).publicKeyX963()
    let interruption = OneShotLifecycleInterruption(
        checkpoint: .cleanupRequiredPersisted
    )
    let interrupted = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { backing == .secureEnclave },
        keyStore: failingStore,
        recordStore: fixture.recordStore,
        interruption: interruption.call
    )

    #expect(throws: LifecycleTestInterruption.injected) {
        _ = try interrupted.record(
            evidence: .serverCommitted,
            operationID: fixture.operationID,
            kind: .rotation
        )
    }
    #expect(try fixture.recordStore.loadLifecycleState()?.phase == .cleanupRequired)

    let recovered = try fixture.provider().recover()
    #expect(recovered.phase == nil)
    #expect(try #require(recovered.activeSigningKey).publicKeyX963() == stagedPublicKey)
    #expect(
        try fixture.keyStore.loadSigningKey(
            backing: backing,
            locator: "signing-key"
        ) == nil
    )
}

private func exerciseNativeDiscardDeletionFailure(
    backing: DeviceIdentityKeyBacking
) throws {
    deviceIdentityKeychainTestLock.lock()
    defer { deviceIdentityKeychainTestLock.unlock() }
    let fixture = try NativeLifecycleTestFixture(backing: backing)
    defer { fixture.cleanup() }
    _ = try fixture.provider().stage(
        operationID: fixture.operationID,
        kind: .rotation
    )
    let failingStore = OneShotDeleteFailingLocatedKeyStore(
        base: fixture.keyStore,
        failingLocator: fixture.stagedLocator
    )
    let failingProvider = DeviceIdentityLifecycleKeyProvider(
        secureEnclaveIsAvailable: { backing == .secureEnclave },
        keyStore: failingStore,
        recordStore: fixture.recordStore
    )

    #expect(throws: LifecycleTestKeyStoreError.injected) {
        _ = try failingProvider.record(
            evidence: .oldKeyAuthenticated,
            operationID: fixture.operationID,
            kind: .rotation
        )
    }
    #expect(try fixture.recordStore.loadLifecycleState()?.phase == .discarding)

    let recovered = try fixture.provider().recover()
    #expect(recovered.phase == nil)
    #expect(try #require(recovered.activeSigningKey).publicKeyX963() == fixture.activePublicKey)
    #expect(
        try fixture.keyStore.loadSigningKey(
            backing: backing,
            locator: fixture.stagedLocator
        ) == nil
    )
}

private final class OneShotDeleteFailingLocatedKeyStore: DeviceIdentityLocatedKeyStore,
    @unchecked Sendable
{
    private let base: NativeDeviceIdentityLocatedKeyStore
    private let failingLocator: String
    private let lock = NSLock()
    private var hasFailed = false

    init(base: NativeDeviceIdentityLocatedKeyStore, failingLocator: String) {
        self.base = base
        self.failingLocator = failingLocator
    }

    func loadSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> (any DeviceIdentitySigningKey)? {
        try base.loadSigningKey(backing: backing, locator: locator)
    }

    func createSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> any DeviceIdentitySigningKey {
        try base.createSigningKey(backing: backing, locator: locator)
    }

    func deleteSigningKey(
        backing: DeviceIdentityKeyBacking,
        locator: String
    ) throws -> Bool {
        let mustFail = lock.withLock {
            if locator == failingLocator, !hasFailed {
                hasFailed = true
                return true
            }
            return false
        }
        if mustFail {
            throw LifecycleTestKeyStoreError.injected
        }
        return try base.deleteSigningKey(backing: backing, locator: locator)
    }
}

private final class NativeLifecycleTestFixture: @unchecked Sendable {
    let namespace = "com.brewmdm.tests.device-identity.\(UUID().uuidString)"
    let operationID = UUID()
    let backing: DeviceIdentityKeyBacking
    let keyStore: NativeDeviceIdentityLocatedKeyStore
    let recordStore: KeychainDeviceIdentityLifecycleRecordStore
    let activePublicKey: Data

    var stagedLocator: String {
        "lifecycle.rotation.\(operationID.uuidString.lowercased()).\(backing.rawValue)"
    }

    init(backing: DeviceIdentityKeyBacking) throws {
        self.backing = backing
        self.keyStore = NativeDeviceIdentityLocatedKeyStore(namespace: namespace)
        self.recordStore = KeychainDeviceIdentityLifecycleRecordStore(
            service: namespace + ".lifecycle-state"
        )
        let active = try keyStore.createSigningKey(
            backing: backing,
            locator: "signing-key"
        )
        self.activePublicKey = try active.publicKeyX963()
        try recordStore.replaceActivePointer(
            expected: nil,
            with: DeviceIdentityKeyPointer(
                backing: backing,
                locator: "signing-key",
                signingKey: active
            )
        )
    }

    func provider(
        interruption: @escaping @Sendable (DeviceIdentityLifecycleCheckpoint) throws -> Void = {
            _ in
        }
    ) -> DeviceIdentityLifecycleKeyProvider {
        DeviceIdentityLifecycleKeyProvider(
            secureEnclaveIsAvailable: { self.backing == .secureEnclave },
            keyStore: keyStore,
            recordStore: recordStore,
            interruption: interruption
        )
    }

    func cleanup() {
        deleteProductionLifecycleTestRecords(
            namespace: namespace,
            operationID: operationID
        )
    }
}

let deviceIdentityKeychainTestLock = NSLock()
