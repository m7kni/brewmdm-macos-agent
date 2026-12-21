import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMPolicy

@Suite("Policy trust manager")
struct PolicyTrustManagerTests {
  @Test("bootstrap requires exact opaque enrollment authority and absent state")
  func bootstrapRequiresExactAuthorityAndAbsentState() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)

    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())

    let state = try #require(await store.validState())
    #expect(state.lastKnownGood == nil)
    #expect(state.pinnedTrust.instanceId == fixture.instanceId)
    #expect(state.pinnedTrust.deviceId == fixture.deviceId)
    #expect(state.pinnedTrust.policyKeyEpoch == 3)
    #expect(state.pinnedTrust.policyRootPublicKey == fixture.rootPublicKey)
    #expect(state.pinnedTrust.policyRootFingerprint == fixture.rootFingerprint)

    await #expect(throws: PolicyTrustManagerError.bootstrapRejected) {
      try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    }
    #expect(await store.validState() == state)
  }

  @Test("a fresh different-instance bootstrap atomically replaces stale trust")
  func differentInstanceBootstrapReplacesOnlyAfterVerification() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    #expect(try await manager.accept(fixture.bundle()) == .accepted)
    let stale = try #require(await store.validState())
    let replacement = try fixture.replacementBootstrap(
      instanceId: fixture.otherInstanceId,
      deviceId: fixture.otherDeviceId,
      rootKey: fixture.nextRootKey
    )
    var unverified = replacement.bootstrap
    unverified.signature = PolicyTrustFixture.placeholderSignature

    await #expect(throws: PolicyTrustManagerError.bootstrapRejected) {
      try await manager.reconcile(unverified, authority: replacement.authority)
    }
    #expect(await store.validState() == stale)
    await #expect(throws: PolicyTrustManagerError.bootstrapRejected) {
      try await manager.bootstrap(replacement.bootstrap, authority: replacement.authority)
    }
    #expect(await store.validState() == stale)

    try await manager.reconcile(replacement.bootstrap, authority: replacement.authority)

    let replaced = try #require(await store.validState())
    #expect(replaced.lastKnownGood == nil)
    #expect(replaced.pinnedTrust.instanceId == fixture.otherInstanceId)
    #expect(replaced.pinnedTrust.deviceId == fixture.otherDeviceId)
    #expect(replaced.pinnedTrust.policyKeyEpoch == 3)
    #expect(replaced.pinnedTrust.policyRootPublicKey == fixture.nextRootPublicKey)
    #expect(replaced.pinnedTrust.policyRootFingerprint == fixture.nextRootFingerprint)
  }

  @Test("same-instance re-enrollment may repin only the exact existing root")
  func sameInstanceNewDeviceRequiresExactPinnedRoot() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    #expect(try await manager.accept(fixture.bundle()) == .accepted)
    let stale = try #require(await store.validState())
    let substitutedRoot = try fixture.replacementBootstrap(
      instanceId: fixture.instanceId,
      deviceId: fixture.otherDeviceId,
      rootKey: fixture.nextRootKey
    )

    await #expect(throws: PolicyTrustManagerError.bootstrapRejected) {
      try await manager.reconcile(
        substitutedRoot.bootstrap,
        authority: substitutedRoot.authority
      )
    }
    #expect(await store.validState() == stale)

    let replacement = try fixture.replacementBootstrap(
      instanceId: fixture.instanceId,
      deviceId: fixture.otherDeviceId,
      rootKey: fixture.rootKey
    )
    try await manager.reconcile(replacement.bootstrap, authority: replacement.authority)

    let replaced = try #require(await store.validState())
    #expect(replaced.lastKnownGood == nil)
    #expect(replaced.pinnedTrust.instanceId == fixture.instanceId)
    #expect(replaced.pinnedTrust.deviceId == fixture.otherDeviceId)
    #expect(replaced.pinnedTrust.policyKeyEpoch == 3)
    #expect(replaced.pinnedTrust.policyRootPublicKey == fixture.rootPublicKey)
    #expect(replaced.pinnedTrust.policyRootFingerprint == fixture.rootFingerprint)
  }

  @Test("bootstrap requirement distinguishes absent current and changed authority")
  func bootstrapRequirementUsesFreshEnrollmentAuthority() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)

    #expect(
      try await manager.bootstrapRequirement(authority: fixture.authority()) == .absentState
    )
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    #expect(
      try await manager.bootstrapRequirement(authority: fixture.authority()) == .notRequired
    )
    #expect(
      try await manager.bootstrapRequirement(
        authority: fixture.authority(substitution: .instance)
      ) == .authorityChanged
    )
    #expect(
      try await manager.bootstrapRequirement(
        authority: fixture.authority(substitution: .device)
      ) == .authorityChanged
    )
  }

  @Test(
    "bootstrap rejects instance device fingerprint authority origin and epoch substitutions",
    arguments: PolicyBootstrapSubstitution.allCases
  )
  func bootstrapRejectsExpectedContextSubstitutions(
    substitution: PolicyBootstrapSubstitution
  ) async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)

    await #expect(throws: PolicyTrustManagerError.bootstrapRejected) {
      try await manager.bootstrap(
        fixture.bootstrap,
        authority: fixture.authority(substitution: substitution)
      )
    }
    #expect(await store.recordKind() == .absent)
  }

  @Test("corrupt state never enters bootstrap")
  func corruptStateNeverRepins() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore(record: .corrupt)
    let manager = PolicyTrustManager(store: store)

    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    }
    #expect(await store.recordKind() == .corrupt)
  }

  @Test("bootstrap rejects root and root-fingerprint substitutions")
  func bootstrapRejectsRootSubstitutions() async throws {
    let fixture = try PolicyTrustFixture()
    var wrongFingerprint = fixture.bootstrap
    wrongFingerprint.policyRootFingerprint = fixture.nextRootFingerprint
    var wrongRoot = fixture.bootstrap
    wrongRoot.policyRootPublicKey = fixture.nextRootPublicKey

    for candidate in [wrongFingerprint, wrongRoot] {
      let store = PolicyTrustManagerTestStore()
      await #expect(throws: PolicyTrustManagerError.bootstrapRejected) {
        try await PolicyTrustManager(store: store).bootstrap(
          candidate,
          authority: fixture.authority()
        )
      }
      #expect(await store.recordKind() == .absent)
    }
  }

  @Test("opaque authority and errors expose only fixed redacted descriptions")
  func authorityAndErrorsAreRedacted() throws {
    let authority = try PolicyTrustFixture().authority()
    #expect(String(describing: authority) == "PolicyBootstrapAuthority(<redacted>)")
    #expect(String(reflecting: authority) == "PolicyBootstrapAuthority(<redacted>)")
    let reflected = Dictionary(uniqueKeysWithValues: authority.customMirror.children.compactMap {
      child in child.label.map { ($0, String(describing: child.value)) }
    })
    #expect(reflected == ["value": "<redacted>"])
  }

  @Test("transition pins the exact successor and retains the old last known good")
  func transitionRetainsOldLastKnownGood() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    #expect(try await manager.accept(fixture.bundle()) == .accepted)

    try await manager.transition(fixture.transition())

    let transitioned = try #require(await store.validState())
    #expect(transitioned.pinnedTrust.policyKeyEpoch == 4)
    #expect(transitioned.pinnedTrust.policyRootPublicKey == fixture.nextRootPublicKey)
    #expect(transitioned.pinnedTrust.policyRootFingerprint == fixture.nextRootFingerprint)
    let retained = try #require(transitioned.lastKnownGood)
    #expect(retained.cachedPolicySigningEpoch == 3)
    #expect(retained.baselineRevision == 7)
    #expect(retained.effectiveRevision == 11)

    await #expect(throws: PolicyTrustManagerError.bundleRejected) {
      try await manager.accept(fixture.bundle())
    }
    #expect(await store.validState() == transitioned)

    #expect(
      try await manager.accept(
        fixture.bundle(
          baselineRevision: 7,
          effectiveRevision: 12,
          signingKeyEpoch: 4,
          signingKeys: [(3, fixture.rootKey), (4, fixture.nextRootKey)]
        )
      ) == .accepted
    )
    let updated = try #require(await store.validState())
    #expect(updated.lastKnownGood?.cachedPolicySigningEpoch == 4)
  }

  @Test(
    "restart retains only LKG verification root, blocks a root-chain gap, and refreshes under active root"
  )
  func restartPreservesVerificationChainWithoutGrantingAcceptanceAuthority() async throws {
    let fixture = try PolicyTrustFixture()
    let initialStore = InMemoryPolicyTrustStore()
    let initialManager = PolicyTrustManager(store: initialStore)
    try await initialManager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    #expect(try await initialManager.accept(fixture.bundle()) == .accepted)
    try await initialManager.transition(fixture.transition())

    let transitionRecord = try #require(await initialStore.encodedRecordForTesting())
    let retained = try #require(
      VerifiedPolicyStateCodec.decode(transitionRecord).lastKnownGood
    )
    #expect(retained.cachedPolicySigningEpoch == 3)
    #expect(retained.verificationIdentity.instanceId == fixture.instanceId)
    #expect(retained.verificationIdentity.deviceId == fixture.deviceId)
    #expect(retained.verificationIdentity.signingKeyEpoch == 3)
    #expect(retained.verificationIdentity.rootPublicKey == fixture.rootPublicKey)
    #expect(retained.verificationIdentity.rootFingerprint == fixture.rootFingerprint)

    let restartedStore = InMemoryPolicyTrustStore(
      corruptRecordForTesting: transitionRecord
    )
    let restartedManager = PolicyTrustManager(store: restartedStore)

    for oldRootOnly in [
      try fixture.bundle(),
      try fixture.bundle(
        effectiveRevision: 12,
        signingKeyEpoch: 4,
        signingKeys: [(4, fixture.rootKey)]
      ),
    ] {
      await #expect(throws: PolicyTrustManagerError.bundleRejected) {
        try await restartedManager.accept(oldRootOnly)
      }
    }
    await #expect(throws: PolicyTrustManagerError.transitionRejected) {
      try await restartedManager.transition(fixture.secondTransition())
    }
    #expect(await restartedStore.encodedRecordForTesting() == transitionRecord)

    #expect(
      try await restartedManager.accept(
        fixture.bundle(
          effectiveRevision: 12,
          signingKeyEpoch: 4,
          signingKeys: [(4, fixture.nextRootKey)]
        )
      ) == .accepted
    )
    let refreshedRecord = try #require(await restartedStore.encodedRecordForTesting())
    let refreshed = try #require(
      VerifiedPolicyStateCodec.decode(refreshedRecord).lastKnownGood
    )
    #expect(refreshed.cachedPolicySigningEpoch == 4)
    #expect(refreshed.verificationIdentity.signingKeyEpoch == 4)
    #expect(refreshed.verificationIdentity.rootPublicKey == fixture.nextRootPublicKey)
    #expect(refreshed.verificationIdentity.rootFingerprint == fixture.nextRootFingerprint)

    try await restartedManager.transition(fixture.secondTransition())
    let secondTransitionRecord = try #require(
      await restartedStore.encodedRecordForTesting()
    )
    let secondTransitionState = try VerifiedPolicyStateCodec.decode(secondTransitionRecord)
    #expect(secondTransitionState.pinnedTrust.policyKeyEpoch == 5)
    #expect(secondTransitionState.pinnedTrust.policyRootPublicKey == fixture.thirdRootPublicKey)
    #expect(secondTransitionState.lastKnownGood?.cachedPolicySigningEpoch == 4)
    #expect(secondTransitionState.lastKnownGood?.verificationIdentity.signingKeyEpoch == 4)

    let secondRestart = InMemoryPolicyTrustStore(
      corruptRecordForTesting: secondTransitionRecord
    )
    await #expect(throws: PolicyTrustManagerError.bundleRejected) {
      try await PolicyTrustManager(store: secondRestart).accept(
        fixture.bundle(
          effectiveRevision: 13,
          signingKeyEpoch: 4,
          signingKeys: [(4, fixture.nextRootKey)]
        )
      )
    }
  }

  @Test(
    "transition rejects current successor fingerprint proof epoch and distinct-root failures",
    arguments: PolicyTransitionSubstitution.allCases
  )
  func transitionRejectsSubstitutions(
    substitution: PolicyTransitionSubstitution
  ) async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let before = try #require(await store.validState())

    await #expect(throws: PolicyTrustManagerError.transitionRejected) {
      try await manager.transition(try fixture.transition(substitution: substitution))
    }
    #expect(await store.validState() == before)
  }

  @Test("acceptance binds instance device epoch root and fingerprint")
  func acceptanceUsesOnlyCurrentPinnedTrust() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let before = try #require(await store.validState())

    let wrongInstance = try fixture.bundle(instanceId: fixture.otherInstanceId)
    let wrongDevice = try fixture.bundle(deviceId: fixture.otherDeviceId)
    let wrongEpoch = try fixture.bundle(
      signingKeyEpoch: 4,
      signingKeys: [(4, fixture.nextRootKey)]
    )
    for candidate in [wrongInstance, wrongDevice, wrongEpoch] {
      await #expect(throws: PolicyTrustManagerError.bundleRejected) {
        try await manager.accept(candidate)
      }
    }
    #expect(await store.validState() == before)

    let otherTrust = PolicyPinnedTrustV2(
      instanceId: fixture.instanceId,
      deviceId: fixture.deviceId,
      policyKeyEpoch: 3,
      policyRootPublicKey: fixture.nextRootPublicKey,
      policyRootFingerprint: fixture.nextRootFingerprint
    )
    let otherStore = PolicyTrustManagerTestStore(
      record: .valid(try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: otherTrust))
    )
    let otherManager = PolicyTrustManager(store: otherStore)
    await #expect(throws: PolicyTrustManagerError.bundleRejected) {
      try await otherManager.accept(fixture.bundle())
    }
  }

  @Test("transition and bundle acceptance fail closed for missing or corrupt state")
  func mutationsRequireValidState() async throws {
    let fixture = try PolicyTrustFixture()
    for store in [
      PolicyTrustManagerTestStore(),
      PolicyTrustManagerTestStore(record: .corrupt),
    ] {
      let manager = PolicyTrustManager(store: store)
      await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
        try await manager.transition(fixture.transition())
      }
      await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
        try await manager.accept(fixture.bundle())
      }
    }
  }

  @Test("enforcement context is available only from one verified last known good record")
  func enforcementContextRequiresLastKnownGood() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)

    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.enforcementContext(authority: fixture.authority())
    }
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.enforcementContext(authority: fixture.authority())
    }

    let bundle = try fixture.bundle(payload: EffectivePolicyPayloadV2(
      formulae: EffectivePolicyRulesV2(
        admission: .allowlist,
        allowed: ["homebrew/core/curl", "homebrew/core/git", "homebrew/core/wget"],
        required: ["homebrew/core/git"],
        prohibited: ["homebrew/core/wget"]
      ),
      casks: EffectivePolicyRulesV2(
        admission: .open,
        allowed: [],
        required: [],
        prohibited: []
      )
    ))
    #expect(try await manager.accept(bundle) == .accepted)
    let context = try await manager.enforcementContext(authority: fixture.authority())

    #expect(context.effectiveRevision == bundle.effectiveRevision)
    #expect(context.authenticatedEnvelopeDigest == (await store.validState())?.lastKnownGood?.authenticatedEnvelopeDigest)
    #expect(context.catalogueFormulaIdentities == ["homebrew/core/curl", "homebrew/core/git"])
    #expect(context.evaluator.admission(for: PolicyPackageEvaluationInputV2(
      kind: .formula,
      identity: "homebrew/core/git",
      isLocalPath: false
    )) == .admitted)
    #expect(context.upgradeSafety == nil)

    for staleAuthority in [
      fixture.authority(substitution: .instance),
      fixture.authority(substitution: .device),
      fixture.authority(substitution: .epoch),
    ] {
      await #expect(throws: PolicyTrustManagerError.authorityChanged) {
        try await manager.enforcementContext(authority: staleAuthority)
      }
    }
    #expect(await store.validState()?.lastKnownGood?.effectiveRevision == bundle.effectiveRevision)
  }

  @Test("the open default needs verified trust and no accepted policy")
  func openDefaultNeedsVerifiedTrustAndNoPolicy() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)

    // No verified trust yet: nothing opens.
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.openDefaultEnforcementContext(authority: fixture.authority())
    }

    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let context = try await manager.openDefaultEnforcementContext(authority: fixture.authority())

    #expect(context.effectiveRevision == 0)
    #expect(context.instanceId == fixture.instanceId)
    #expect(context.deviceId == fixture.deviceId)
    #expect(context.catalogueFormulaIdentities.isEmpty)
    #expect(context.localHomebrewWrites == nil)
    #expect(context.versionCeilings == nil)
    #expect(context.upgradeSafety == nil)
    #expect(context.evaluator.prohibitedFormulae.isEmpty)
    #expect(context.evaluator.prohibitedCasks.isEmpty)
    for (kind, identity) in [
      (PolicyPackageKindV2.formula, "homebrew/core/git"),
      (.cask, "homebrew/cask/firefox"),
    ] {
      #expect(context.evaluator.admission(for: PolicyPackageEvaluationInputV2(
        kind: kind, identity: identity, isLocalPath: false
      )) == .admitted)
    }
    // The strict read is unchanged: no policy is still no enforcement context.
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.enforcementContext(authority: fixture.authority())
    }

    for staleAuthority in [
      fixture.authority(substitution: .instance),
      fixture.authority(substitution: .device),
      fixture.authority(substitution: .epoch),
    ] {
      await #expect(throws: PolicyTrustManagerError.authorityChanged) {
        try await manager.openDefaultEnforcementContext(authority: staleAuthority)
      }
    }

    // Once a policy is accepted the device is never open again.
    #expect(try await manager.accept(fixture.bundle()) == .accepted)
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.openDefaultEnforcementContext(authority: fixture.authority())
    }
  }

  @Test("a signed v3 candidate is accepted then decoded after durable restart")
  func versionLockV3PersistsAcrossRestart() async throws {
    let fixture = try PolicyTrustFixture()
    let directory = try PolicyStoreDirectoryFixture()
    let initialStore = directory.store()
    let initialManager = PolicyTrustManager(store: initialStore)
    try await initialManager.bootstrap(fixture.bootstrap, authority: fixture.authority())

    #expect(try await initialManager.accept(fixture.versionLockCandidate()) == .accepted)

    let restartedStore = directory.store()
    let restartedManager = PolicyTrustManager(store: restartedStore)
    let context = try await restartedManager.enforcementContext(authority: fixture.authority())
    let persistedState: VerifiedPolicyLastKnownGood? = try await restartedStore.transaction { record in
      guard case .valid(let state) = record else { return .noChange(nil) }
      return .noChange(state.lastKnownGood)
    }
    let persisted = try #require(persistedState)
    #expect(persisted.protocolVersion == 3)
    #expect(context.effectiveRevision == persisted.effectiveRevision)
  }

  @Test("a present signed v9 assignment survives verified cache readback", arguments: [false, true])
  func versionLockV9Readback(denyLocalWrites: Bool) async throws {
    let fixture = try PolicyTrustFixture()
    let capabilities = PolicyTrustFixture.v9LockFixtureCapabilities
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())

    let envelope = try fixture.signedVersionLockV9(denyLocalWrites: denyLocalWrites)
    let body = try EffectivePolicyProtocolV9.encodeEffectivePolicyV9(envelope, capabilities: capabilities)
    #expect(throws: EffectivePolicyProtocolError.invalidEnvelope) {
      try TolerantEffectivePolicyEnvelope.decode(body)
    }
    let candidate = try TolerantEffectivePolicyEnvelope.decode(body, v9Capabilities: capabilities)
    await #expect(throws: PolicyTrustManagerError.bundleRejected) {
      try await manager.accept(candidate)
    }
    #expect(await store.validState()?.lastKnownGood == nil)
    #expect(try await manager.accept(candidate, v9Capabilities: capabilities) == .accepted)

    let accepted = try #require(await store.validState())
    #expect(throws: TolerantEffectivePolicyEnvelopeError.invalidEnvelope) {
      try VerifiedPolicyStateCodec.encode(accepted)
    }
    let bytes = try VerifiedPolicyStateCodec.encode(accepted, v9Capabilities: capabilities)
    #expect(throws: TolerantEffectivePolicyEnvelopeError.invalidEnvelope) {
      try VerifiedPolicyStateCodec.decode(bytes)
    }
    let restored = try VerifiedPolicyStateCodec.decode(bytes, v9Capabilities: capabilities)
    let cached = try #require(restored.lastKnownGood)
    let assignment = try #require(cached.v9VersionLockAssignment)
    #expect(assignment.manifestDigest == String(repeating: "a", count: 64))
    #expect(assignment.snapshotId == String(repeating: "b", count: 64))
    #expect(assignment.effectiveRevision == 11)
    #expect(cached.effectiveRevision == 11)
    #expect(cached.payload.upgradeSafety?.quietHours == .init(startMinute: 60, endMinute: 120, timeZone: "Etc/UTC"))
    #expect(cached.localHomebrewWrites == (denyLocalWrites ? .deny : nil))

    let restartedStore = PolicyTrustManagerTestStore(record: .valid(restored))
    let restarted = PolicyTrustManager(store: restartedStore)
    #expect(try await restarted.accept(candidate, v9Capabilities: capabilities) == .idempotent)
    let previous = try fixture.signedVersionLockV9(effectiveRevision: 10, denyLocalWrites: denyLocalWrites)
    let previousBody = try EffectivePolicyProtocolV9.encodeEffectivePolicyV9(previous, capabilities: capabilities)
    let rollback = try TolerantEffectivePolicyEnvelope.decode(previousBody, v9Capabilities: capabilities)
    await #expect(throws: PolicyTrustManagerError.rollback) {
      try await restarted.accept(rollback, v9Capabilities: capabilities)
    }
    #expect(await restartedStore.validState() == restored)
  }

  @Test("a present v9 assignment needs both a pinned signature and the envelope's exact revision")
  func versionLockV9RefusesMismatches() async throws {
    let fixture = try PolicyTrustFixture()
    let capabilities = PolicyTrustFixture.v9LockFixtureCapabilities
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let trustOnly = try #require(await store.validState())

    let wrongKey = try fixture.signedVersionLockV9(signingKey: fixture.unrelatedKey)
    let body = try EffectivePolicyProtocolV9.encodeEffectivePolicyV9(wrongKey, capabilities: capabilities)
    let candidate = try TolerantEffectivePolicyEnvelope.decode(body, v9Capabilities: capabilities)
    await #expect(throws: PolicyTrustManagerError.bundleRejected) {
      try await manager.accept(candidate, v9Capabilities: capabilities)
    }
    #expect(await store.validState() == trustOnly)

    let mismatchedRevision = try fixture.signedVersionLockV9WithMismatchedRevision()
    #expect(throws: EffectivePolicyProtocolError.invalidEnvelope) {
      try TolerantEffectivePolicyEnvelope.decode(mismatchedRevision, v9Capabilities: capabilities)
    }
  }

  @Test("baseline and effective revisions are independently monotonic with exact retry only")
  func revisionsRetryRollbackAndEquivocation() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let initial = try fixture.bundle()

    #expect(try await manager.accept(initial) == .accepted)
    let accepted = try #require(await store.validState())
    #expect(try await manager.accept(initial) == .idempotent)
    #expect(await store.validState() == accepted)

    for rollback in [
      try fixture.bundle(baselineRevision: 6, effectiveRevision: 12),
      try fixture.bundle(baselineRevision: 8, effectiveRevision: 10),
      try fixture.bundle(baselineRevision: 8, effectiveRevision: 11),
    ] {
      await #expect(throws: PolicyTrustManagerError.rollback) {
        try await manager.accept(rollback)
      }
      #expect(await store.validState() == accepted)
    }

    await #expect(throws: PolicyTrustManagerError.equivocation) {
      try await manager.accept(fixture.bundle(issuedAt: 1_785_753_601))
    }
    await #expect(throws: PolicyTrustManagerError.equivocation) {
      try await manager.accept(fixture.bundle(payload: fixture.changedPayload))
    }
    var reSigned = try fixture.bundle()
    for _ in 0..<8 where reSigned.signatures == initial.signatures {
      reSigned = try fixture.bundle()
    }
    #expect(reSigned.signatures != initial.signatures)
    await #expect(throws: PolicyTrustManagerError.equivocation) {
      try await manager.accept(reSigned)
    }
    #expect(await store.validState() == accepted)

    #expect(
      try await manager.accept(
        fixture.bundle(baselineRevision: 7, effectiveRevision: 12)
      ) == .accepted
    )
    #expect(
      try await manager.accept(
        fixture.bundle(baselineRevision: 100, effectiveRevision: 13)
      ) == .accepted
    )
    let final = try #require(await store.validState()?.lastKnownGood)
    #expect(final.baselineRevision == 100)
    #expect(final.effectiveRevision == 13)
  }

  @Test("competing same-coordinate envelopes re-read state inside the transaction")
  func competingEnvelopesAreLinearized() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let first = try fixture.bundle(issuedAt: 1_785_753_600)
    let second = try fixture.bundle(issuedAt: 1_785_753_601)

    async let firstResult = captureAcceptance(manager, first)
    async let secondResult = captureAcceptance(manager, second)
    let outcomes = await [firstResult, secondResult]

    #expect(outcomes.filter { $0 == .accepted }.count == 1)
    #expect(outcomes.filter { $0 == .equivocation }.count == 1)
    let persisted = try #require(await store.validState()?.lastKnownGood)
    #expect(persisted.baselineRevision == 7)
    #expect(persisted.effectiveRevision == 11)
  }

  @Test("store contention and persistence failures are fixed and redacted")
  func mapsStoreFailuresToFixedErrors() async throws {
    let fixture = try PolicyTrustFixture()
    let contention = PolicyTrustManagerTestStore(failure: .contention)
    let persistence = PolicyTrustManagerTestStore(failure: .persistenceFailure)

    await #expect(throws: PolicyTrustManagerError.contention) {
      try await PolicyTrustManager(store: contention).bootstrap(
        fixture.bootstrap,
        authority: fixture.authority()
      )
    }
    await #expect(throws: PolicyTrustManagerError.persistenceFailure) {
      try await PolicyTrustManager(store: persistence).bootstrap(
        fixture.bootstrap,
        authority: fixture.authority()
      )
    }
    #expect(String(describing: PolicyTrustManagerError.bundleRejected) == "bundle-rejected")
    #expect(String(reflecting: PolicyTrustManagerError.persistenceFailure) == "persistence-failure")
  }
}

enum PolicyBootstrapSubstitution: CaseIterable, Sendable {
  case instance
  case device
  case deviceKeyFingerprint
  case deviceAuthorityVersion
  case origin
  case epoch
}

enum PolicyTransitionSubstitution: CaseIterable, Sendable {
  case instance
  case currentFingerprint
  case successorEpoch
  case successorFingerprint
  case proof
  case sameRoot
}

private enum CapturedAcceptance: Equatable, Sendable {
  case accepted
  case equivocation
  case unexpected
}

private func captureAcceptance(
  _ manager: PolicyTrustManager<PolicyTrustManagerTestStore>,
  _ envelope: EffectivePolicyEnvelopeV2
) async -> CapturedAcceptance {
  do {
    return try await manager.accept(envelope) == .accepted ? .accepted : .unexpected
  } catch PolicyTrustManagerError.equivocation {
    return .equivocation
  } catch {
    return .unexpected
  }
}

private enum PolicyTrustManagerTestRecordKind: Equatable, Sendable {
  case absent
  case valid
  case corrupt
}

private actor PolicyTrustManagerTestStore: PolicyTrustStore {
  private var record: PolicyTrustStoreRecord
  private var failure: PolicyTrustStoreError?

  init(
    record: PolicyTrustStoreRecord = .absent,
    failure: PolicyTrustStoreError? = nil
  ) {
    self.record = record
    self.failure = failure
  }

  func transaction<Result: Sendable>(
    _ body: @Sendable (PolicyTrustStoreRecord) throws -> PolicyTrustStoreMutation<Result>
  ) async throws -> Result {
    if let failure {
      self.failure = nil
      throw failure
    }
    switch try body(record) {
    case .noChange(let result):
      return result
    case .replace(let state, let result):
      record = .valid(state)
      return result
    }
  }

  func validState() -> VerifiedPolicyState? {
    guard case .valid(let state) = record else { return nil }
    return state
  }

  func recordKind() -> PolicyTrustManagerTestRecordKind {
    switch record {
    case .absent: .absent
    case .valid: .valid
    case .corrupt: .corrupt
    }
  }
}

private struct PolicyTrustFixture {
  let instanceId = "00112233-4455-6677-8899-aabbccddeeff"
  let deviceId = "10213243-5465-7687-98a9-bacbdcedfe0f"
  let otherInstanceId = "11223344-5566-7788-99aa-bbccddeeff00"
  let otherDeviceId = "21324354-6576-8798-a9ba-cbdcedfe0f10"
  let deviceKeyFingerprint: String
  let rootKey: P256.Signing.PrivateKey
  let nextRootKey: P256.Signing.PrivateKey
  let thirdRootKey: P256.Signing.PrivateKey
  let unrelatedKey: P256.Signing.PrivateKey
  let rootPublicKey: String
  let nextRootPublicKey: String
  let thirdRootPublicKey: String
  let rootFingerprint: String
  let nextRootFingerprint: String
  let thirdRootFingerprint: String
  let bootstrap: PolicyTrustBootstrapV2

  init() throws {
    rootKey = P256.Signing.PrivateKey()
    nextRootKey = P256.Signing.PrivateKey()
    thirdRootKey = P256.Signing.PrivateKey()
    unrelatedKey = P256.Signing.PrivateKey()
    rootPublicKey = Self.publicKey(rootKey)
    nextRootPublicKey = Self.publicKey(nextRootKey)
    thirdRootPublicKey = Self.publicKey(thirdRootKey)
    rootFingerprint = try EffectivePolicyProtocolV2.keyFingerprint(rootPublicKey)
    nextRootFingerprint = try EffectivePolicyProtocolV2.keyFingerprint(nextRootPublicKey)
    thirdRootFingerprint = try EffectivePolicyProtocolV2.keyFingerprint(thirdRootPublicKey)
    deviceKeyFingerprint = Self.digest(Data("active-device-key".utf8))

    var candidate = PolicyTrustBootstrapV2(
      instanceId: instanceId,
      deviceId: deviceId,
      deviceKeyFingerprint: deviceKeyFingerprint,
      deviceAuthorityVersion: 9,
      canonicalOrigin: "https://control.brewmdm.example",
      policyKeyEpoch: 3,
      policyRootPublicKey: rootPublicKey,
      policyRootFingerprint: rootFingerprint,
      signature: Self.placeholderSignature
    )
    candidate.signature = try Self.signature(rootKey, for: EffectivePolicyProtocolV2.buildBootstrapBytes(candidate))
    bootstrap = candidate
  }

  var changedPayload: EffectivePolicyPayloadV2 {
    EffectivePolicyPayloadV2(
      formulae: EffectivePolicyRulesV2(
        admission: .open,
        allowed: [],
        required: ["homebrew/core/git"],
        prohibited: []
      ),
      casks: EffectivePolicyRulesV2(
        admission: .open,
        allowed: [],
        required: [],
        prohibited: []
      )
    )
  }

  func authority(
    substitution: PolicyBootstrapSubstitution? = nil
  ) -> PolicyBootstrapAuthority {
    PolicyBootstrapAuthority(
      instanceId: substitution == .instance ? otherInstanceId : instanceId,
      deviceId: substitution == .device ? otherDeviceId : deviceId,
      activeDeviceKeyFingerprint: substitution == .deviceKeyFingerprint
        ? Self.digest(Data("other-device-key".utf8)) : deviceKeyFingerprint,
      deviceAuthorityVersion: substitution == .deviceAuthorityVersion ? 10 : 9,
      canonicalOrigin: substitution == .origin
        ? "https://other.brewmdm.example" : "https://control.brewmdm.example",
      expectedPolicyKeyEpoch: substitution == .epoch ? 4 : 3
    )
  }

  func replacementBootstrap(
    instanceId: String,
    deviceId: String,
    rootKey: P256.Signing.PrivateKey,
    policyKeyEpoch: UInt64 = 3
  ) throws -> (bootstrap: PolicyTrustBootstrapV2, authority: PolicyBootstrapAuthority) {
    let rootPublicKey = Self.publicKey(rootKey)
    let rootFingerprint = try EffectivePolicyProtocolV2.keyFingerprint(rootPublicKey)
    var bootstrap = PolicyTrustBootstrapV2(
      instanceId: instanceId,
      deviceId: deviceId,
      deviceKeyFingerprint: deviceKeyFingerprint,
      deviceAuthorityVersion: 9,
      canonicalOrigin: "https://control.brewmdm.example",
      policyKeyEpoch: policyKeyEpoch,
      policyRootPublicKey: rootPublicKey,
      policyRootFingerprint: rootFingerprint,
      signature: Self.placeholderSignature
    )
    bootstrap.signature = try Self.signature(
      rootKey,
      for: EffectivePolicyProtocolV2.buildBootstrapBytes(bootstrap)
    )
    return (
      bootstrap,
      PolicyBootstrapAuthority(
        instanceId: instanceId,
        deviceId: deviceId,
        activeDeviceKeyFingerprint: deviceKeyFingerprint,
        deviceAuthorityVersion: 9,
        canonicalOrigin: "https://control.brewmdm.example",
        expectedPolicyKeyEpoch: policyKeyEpoch
      )
    )
  }

  func transition(
    substitution: PolicyTransitionSubstitution? = nil
  ) throws -> PolicyTrustTransitionV2 {
    var candidate = PolicyTrustTransitionV2(
      instanceId: substitution == .instance ? otherInstanceId : instanceId,
      currentKeyEpoch: 3,
      currentKeyFingerprint: substitution == .currentFingerprint
        ? nextRootFingerprint : rootFingerprint,
      nextKeyEpoch: substitution == .successorEpoch ? 5 : 4,
      nextPolicyRootPublicKey: substitution == .sameRoot ? rootPublicKey : nextRootPublicKey,
      nextKeyFingerprint: substitution == .sameRoot
        ? rootFingerprint
        : (substitution == .successorFingerprint ? rootFingerprint : nextRootFingerprint),
      rootSignature: Self.placeholderSignature,
      newKeyProof: Self.placeholderSignature
    )
    if substitution == .successorEpoch || substitution == .successorFingerprint {
      return candidate
    }
    candidate.rootSignature = try Self.signature(
      rootKey,
      for: EffectivePolicyProtocolV2.buildTransitionBytes(candidate)
    )
    candidate.newKeyProof = try Self.signature(
      substitution == .proof ? unrelatedKey : (substitution == .sameRoot ? rootKey : nextRootKey),
      for: EffectivePolicyProtocolV2.buildTransitionBytes(candidate, proofOfPossession: true)
    )
    return candidate
  }

  func secondTransition() throws -> PolicyTrustTransitionV2 {
    var candidate = PolicyTrustTransitionV2(
      instanceId: instanceId,
      currentKeyEpoch: 4,
      currentKeyFingerprint: nextRootFingerprint,
      nextKeyEpoch: 5,
      nextPolicyRootPublicKey: thirdRootPublicKey,
      nextKeyFingerprint: thirdRootFingerprint,
      rootSignature: Self.placeholderSignature,
      newKeyProof: Self.placeholderSignature
    )
    candidate.rootSignature = try Self.signature(
      nextRootKey,
      for: EffectivePolicyProtocolV2.buildTransitionBytes(candidate)
    )
    candidate.newKeyProof = try Self.signature(
      thirdRootKey,
      for: EffectivePolicyProtocolV2.buildTransitionBytes(candidate, proofOfPossession: true)
    )
    return candidate
  }

  func bundle(
    instanceId: String? = nil,
    deviceId: String? = nil,
    baselineRevision: UInt64 = 7,
    effectiveRevision: UInt64 = 11,
    signingKeyEpoch: UInt64 = 3,
    issuedAt: UInt64 = 1_785_753_600,
    payload: EffectivePolicyPayloadV2? = nil,
    signingKeys: [(UInt64, P256.Signing.PrivateKey)]? = nil
  ) throws -> EffectivePolicyEnvelopeV2 {
    let payload = payload ?? EffectivePolicyPayloadV2(
      formulae: EffectivePolicyRulesV2(
        admission: .open,
        allowed: [],
        required: [],
        prohibited: []
      ),
      casks: EffectivePolicyRulesV2(
        admission: .open,
        allowed: [],
        required: [],
        prohibited: []
      )
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    let keys = signingKeys ?? [(signingKeyEpoch, rootKey)]
    var envelope = EffectivePolicyEnvelopeV2(
      instanceId: instanceId ?? self.instanceId,
      deviceId: deviceId ?? self.deviceId,
      baselineRevision: baselineRevision,
      effectiveRevision: effectiveRevision,
      signingKeyEpoch: signingKeyEpoch,
      issuedAt: issuedAt,
      payload: payload,
      canonicalPayloadSha256: Self.digest(payloadBytes),
      canonicalPayloadLength: UInt64(payloadBytes.count),
      signatures: keys.map {
        EffectivePolicySignatureV2(epoch: $0.0, signature: Self.placeholderSignature)
      }
    )
    let signedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(envelope)
    envelope.signatures = try keys.map {
      EffectivePolicySignatureV2(epoch: $0.0, signature: try Self.signature($0.1, for: signedBytes))
    }
    return envelope
  }

  func versionLockCandidate() throws -> TolerantEffectivePolicyEnvelope {
    let v2 = try bundle()
    guard var root = try JSONSerialization.jsonObject(with: JSONEncoder().encode(v2)) as? [String: Any],
      var payload = root["payload"] as? [String: Any]
    else { throw VersionLockProtocolError.invalidProtocol }
    root["schemaId"] = "urn:brewmdm:protocol:effective-policy:v3"
    root["protocolVersion"] = 3
    payload["schemaRevision"] = "brewmdm.effective-policy/v3"
    payload["versionLockAssignment"] = [
      "schemaId": "urn:brewmdm:protocol:version-lock-assignment:v1",
      "schemaVersion": 1,
      "semantic": "advisory-desired-state",
      "requiredConsumerCapability": VersionLockProtocolV1.capability,
      "effectiveRevision": v2.effectiveRevision,
      "manifestDigest": String(repeating: "a", count: 64),
      "snapshotId": "snapshot-1",
      "issuedAt": "2026-09-06T12:00:00Z",
    ]
    let v3Payload = try JSONDecoder().decode(
      EffectivePolicyPayloadV3.self, from: JSONSerialization.data(withJSONObject: payload)
    )
    let canonicalPayload = try VersionLockProtocolV1.canonicalEffectivePolicyPayloadV3(v3Payload)
    root["payload"] = payload
    root["canonicalPayloadLength"] = canonicalPayload.count
    root["canonicalPayloadSha256"] = Self.digest(canonicalPayload)
    var v3 = try JSONDecoder().decode(
      EffectivePolicyEnvelopeV3.self, from: JSONSerialization.data(withJSONObject: root)
    )
    v3.signatures = [
      .init(epoch: v3.signingKeyEpoch, signature: try Self.signature(
        rootKey,
        for: VersionLockProtocolV1.buildEffectivePolicySignedBytesV3(
          v3, capabilities: [VersionLockProtocolV1.capability]
        )
      ))
    ]
    return try TolerantEffectivePolicyEnvelope.decode(JSONEncoder().encode(v3))
  }

  static let v9LockFixtureCapabilities: Set<String> = [
    "local-homebrew-writes-reader/v1", "upgrade-safety-reader/v1", "version-locking-visibility/v1",
  ]

  func signedVersionLockV9(
    effectiveRevision: UInt64 = 11,
    denyLocalWrites: Bool = true,
    signingKey: P256.Signing.PrivateKey? = nil
  ) throws -> EffectivePolicyEnvelopeV9 {
    let assignment = try JSONDecoder().decode(VersionLockAssignmentV1.self, from: Data("""
      {
        "schemaId": "urn:brewmdm:protocol:version-lock-assignment:v1",
        "schemaVersion": 1,
        "semantic": "advisory-desired-state",
        "requiredConsumerCapability": "version-locking-visibility/v1",
        "effectiveRevision": \(effectiveRevision),
        "manifestDigest": "\(String(repeating: "a", count: 64))",
        "snapshotId": "\(String(repeating: "b", count: 64))",
        "issuedAt": "2027-01-15T08:00:00Z"
      }
      """.utf8))
    let rules = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
    let payload = EffectivePolicyPayloadV9(
      formulae: rules, casks: rules,
      upgradeSafety: EffectivePolicyEnvelopeV2UpgradeSafety(
        quietHours: .init(startMinute: 60, endMinute: 120, timeZone: "Etc/UTC"), packages: []
      ),
      versionLockAssignment: assignment,
      localHomebrewWrites: denyLocalWrites ? .deny : nil
    )
    let canonical = try EffectivePolicyProtocolV9.canonicalEffectivePolicyPayloadV9(payload)
    var envelope = EffectivePolicyEnvelopeV9(
      instanceId: instanceId, deviceId: deviceId, baselineRevision: 7, effectiveRevision: effectiveRevision,
      signingKeyEpoch: 3, issuedAt: 1_800_000_000, payload: payload,
      canonicalPayloadSha256: Self.digest(canonical), canonicalPayloadLength: UInt64(canonical.count)
    )
    let preimage = try EffectivePolicyProtocolV9.buildEffectivePolicySignedBytesV9(
      envelope, capabilities: Self.v9LockFixtureCapabilities
    )
    envelope.signatures = [.init(epoch: 3, signature: try Self.signature(signingKey ?? rootKey, for: preimage))]
    return envelope
  }

  func signedVersionLockV9WithMismatchedRevision() throws -> Data {
    var envelope = try signedVersionLockV9()
    var preimage = try EffectivePolicyProtocolV9.buildEffectivePolicySignedBytesV9(
      envelope, capabilities: Self.v9LockFixtureCapabilities
    )
    let originalDigest = try DeviceAuthenticationProtocolV1.decodeCanonicalBase64URL(
      envelope.canonicalPayloadSha256, expectedByteCount: 32
    )
    let range = try #require(preimage.range(of: originalDigest))
    // Bypass the producer's revision check in the fixture only. Commit to the
    // mismatched payload and re-sign, so a bad digest or signature cannot explain refusal.
    envelope.payload.versionLockAssignment?.effectiveRevision = 12
    let canonical = try EffectivePolicyProtocolV9.canonicalEffectivePolicyPayloadV9(envelope.payload)
    try #require(UInt64(canonical.count) == envelope.canonicalPayloadLength)
    let newDigest = Data(SHA256.hash(data: canonical))
    preimage.replaceSubrange(range, with: newDigest)
    envelope.canonicalPayloadSha256 = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(newDigest)
    envelope.signatures = [.init(epoch: 3, signature: try Self.signature(rootKey, for: preimage))]
    return try JSONEncoder().encode(envelope)
  }

  private static func publicKey(_ key: P256.Signing.PrivateKey) -> String {
    EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
  }

  private static func signature(
    _ key: P256.Signing.PrivateKey,
    for bytes: Data
  ) throws -> String {
    let raw = try key.signature(for: bytes).rawRepresentation
    return try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
      EffectivePolicyProtocolV2.encodeCanonicalBase64URL(raw)
    )
  }

  private static func digest(_ data: Data) -> String {
    EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
  }

  fileprivate static let placeholderSignature =
    "lEOTu7dk0Yvn7z4J_sjOFS3A2IxOoehwCcwOM68mLLl0M7yLYt4w3ZPoTxhSRiJL-cDAHgLA2vnCJMDkCsqopA"
}
