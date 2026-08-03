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
    #expect(state.pinnedTrust.organizationId == fixture.organizationId)
    #expect(state.pinnedTrust.deviceId == fixture.deviceId)
    #expect(state.pinnedTrust.policyKeyEpoch == 3)
    #expect(state.pinnedTrust.policyRootPublicKey == fixture.rootPublicKey)
    #expect(state.pinnedTrust.policyRootFingerprint == fixture.rootFingerprint)

    await #expect(throws: PolicyTrustManagerError.bootstrapRejected) {
      try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    }
    #expect(await store.validState() == state)
  }

  @Test(
    "bootstrap rejects organization device fingerprint authority origin and epoch substitutions",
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
    #expect(retained.verificationIdentity.organizationId == fixture.organizationId)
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

  @Test("acceptance binds organization device epoch root and fingerprint")
  func acceptanceUsesOnlyCurrentPinnedTrust() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let before = try #require(await store.validState())

    let wrongOrganization = try fixture.bundle(organizationId: fixture.otherOrganizationId)
    let wrongDevice = try fixture.bundle(deviceId: fixture.otherDeviceId)
    let wrongEpoch = try fixture.bundle(
      signingKeyEpoch: 4,
      signingKeys: [(4, fixture.nextRootKey)]
    )
    for candidate in [wrongOrganization, wrongDevice, wrongEpoch] {
      await #expect(throws: PolicyTrustManagerError.bundleRejected) {
        try await manager.accept(candidate)
      }
    }
    #expect(await store.validState() == before)

    let otherTrust = PolicyPinnedTrustV1(
      organizationId: fixture.organizationId,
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
  case organization
  case device
  case deviceKeyFingerprint
  case deviceAuthorityVersion
  case origin
  case epoch
}

enum PolicyTransitionSubstitution: CaseIterable, Sendable {
  case organization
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
  _ envelope: EffectivePolicyEnvelopeV1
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
  let organizationId = "00112233-4455-6677-8899-aabbccddeeff"
  let deviceId = "10213243-5465-7687-98a9-bacbdcedfe0f"
  let otherOrganizationId = "11223344-5566-7788-99aa-bbccddeeff00"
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
  let bootstrap: PolicyTrustBootstrapV1

  init() throws {
    rootKey = P256.Signing.PrivateKey()
    nextRootKey = P256.Signing.PrivateKey()
    thirdRootKey = P256.Signing.PrivateKey()
    unrelatedKey = P256.Signing.PrivateKey()
    rootPublicKey = Self.publicKey(rootKey)
    nextRootPublicKey = Self.publicKey(nextRootKey)
    thirdRootPublicKey = Self.publicKey(thirdRootKey)
    rootFingerprint = try EffectivePolicyProtocolV1.keyFingerprint(rootPublicKey)
    nextRootFingerprint = try EffectivePolicyProtocolV1.keyFingerprint(nextRootPublicKey)
    thirdRootFingerprint = try EffectivePolicyProtocolV1.keyFingerprint(thirdRootPublicKey)
    deviceKeyFingerprint = Self.digest(Data("active-device-key".utf8))

    var candidate = PolicyTrustBootstrapV1(
      organizationId: organizationId,
      deviceId: deviceId,
      deviceKeyFingerprint: deviceKeyFingerprint,
      deviceAuthorityVersion: 9,
      canonicalOrigin: "https://control.brewmdm.example",
      policyKeyEpoch: 3,
      policyRootPublicKey: rootPublicKey,
      policyRootFingerprint: rootFingerprint,
      signature: Self.placeholderSignature
    )
    candidate.signature = try Self.signature(rootKey, for: EffectivePolicyProtocolV1.buildBootstrapBytes(candidate))
    bootstrap = candidate
  }

  var changedPayload: EffectivePolicyPayloadV1 {
    EffectivePolicyPayloadV1(
      formulae: EffectivePolicyRulesV1(
        admission: .open,
        allowed: [],
        required: ["homebrew/core/git"],
        prohibited: []
      ),
      casks: EffectivePolicyRulesV1(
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
      organizationId: substitution == .organization ? otherOrganizationId : organizationId,
      deviceId: substitution == .device ? otherDeviceId : deviceId,
      activeDeviceKeyFingerprint: substitution == .deviceKeyFingerprint
        ? Self.digest(Data("other-device-key".utf8)) : deviceKeyFingerprint,
      deviceAuthorityVersion: substitution == .deviceAuthorityVersion ? 10 : 9,
      canonicalOrigin: substitution == .origin
        ? "https://other.brewmdm.example" : "https://control.brewmdm.example",
      expectedPolicyKeyEpoch: substitution == .epoch ? 4 : 3
    )
  }

  func transition(
    substitution: PolicyTransitionSubstitution? = nil
  ) throws -> PolicyTrustTransitionV1 {
    var candidate = PolicyTrustTransitionV1(
      organizationId: substitution == .organization ? otherOrganizationId : organizationId,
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
      for: EffectivePolicyProtocolV1.buildTransitionBytes(candidate)
    )
    candidate.newKeyProof = try Self.signature(
      substitution == .proof ? unrelatedKey : (substitution == .sameRoot ? rootKey : nextRootKey),
      for: EffectivePolicyProtocolV1.buildTransitionBytes(candidate, proofOfPossession: true)
    )
    return candidate
  }

  func secondTransition() throws -> PolicyTrustTransitionV1 {
    var candidate = PolicyTrustTransitionV1(
      organizationId: organizationId,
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
      for: EffectivePolicyProtocolV1.buildTransitionBytes(candidate)
    )
    candidate.newKeyProof = try Self.signature(
      thirdRootKey,
      for: EffectivePolicyProtocolV1.buildTransitionBytes(candidate, proofOfPossession: true)
    )
    return candidate
  }

  func bundle(
    organizationId: String? = nil,
    deviceId: String? = nil,
    baselineRevision: UInt64 = 7,
    effectiveRevision: UInt64 = 11,
    signingKeyEpoch: UInt64 = 3,
    issuedAt: UInt64 = 1_785_753_600,
    payload: EffectivePolicyPayloadV1? = nil,
    signingKeys: [(UInt64, P256.Signing.PrivateKey)]? = nil
  ) throws -> EffectivePolicyEnvelopeV1 {
    let payload = payload ?? EffectivePolicyPayloadV1(
      formulae: EffectivePolicyRulesV1(
        admission: .open,
        allowed: [],
        required: [],
        prohibited: []
      ),
      casks: EffectivePolicyRulesV1(
        admission: .open,
        allowed: [],
        required: [],
        prohibited: []
      )
    )
    let payloadBytes = try EffectivePolicyProtocolV1.canonicalPayloadBytes(payload)
    let keys = signingKeys ?? [(signingKeyEpoch, rootKey)]
    var envelope = EffectivePolicyEnvelopeV1(
      organizationId: organizationId ?? self.organizationId,
      deviceId: deviceId ?? self.deviceId,
      baselineRevision: baselineRevision,
      effectiveRevision: effectiveRevision,
      signingKeyEpoch: signingKeyEpoch,
      issuedAt: issuedAt,
      payload: payload,
      canonicalPayloadSha256: Self.digest(payloadBytes),
      canonicalPayloadLength: UInt64(payloadBytes.count),
      signatures: keys.map {
        EffectivePolicySignatureV1(epoch: $0.0, signature: Self.placeholderSignature)
      }
    )
    let signedBytes = try EffectivePolicyProtocolV1.buildSignedBytes(envelope)
    envelope.signatures = try keys.map {
      EffectivePolicySignatureV1(epoch: $0.0, signature: try Self.signature($0.1, for: signedBytes))
    }
    return envelope
  }

  private static func publicKey(_ key: P256.Signing.PrivateKey) -> String {
    EffectivePolicyProtocolV1.encodeCanonicalBase64URL(key.publicKey.x963Representation)
  }

  private static func signature(
    _ key: P256.Signing.PrivateKey,
    for bytes: Data
  ) throws -> String {
    let raw = try key.signature(for: bytes).rawRepresentation
    return try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
      EffectivePolicyProtocolV1.encodeCanonicalBase64URL(raw)
    )
  }

  private static func digest(_ data: Data) -> String {
    EffectivePolicyProtocolV1.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
  }

  private static let placeholderSignature =
    "lEOTu7dk0Yvn7z4J_sjOFS3A2IxOoehwCcwOM68mLLl0M7yLYt4w3ZPoTxhSRiJL-cDAHgLA2vnCJMDkCsqopA"
}
