import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMPolicy

@Suite("verified policy administrator-contact presentation")
struct VerifiedPolicyAdministratorContactPresentationTests {
  @Test("only a verified signed canonical payload projects its administrator contact")
  func projectsOnlyVerifiedAdministratorContact() async throws {
    let fixture = try AdministratorContactPolicyFixture()
    let store = InMemoryPolicyTrustStore()
    let manager = PolicyTrustManager(store: store)
    let provider = VerifiedPolicyAdministratorContactPresentationProvider(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority)

    let signed = try TolerantEffectivePolicyEnvelope.decode(
      JSONEncoder().encode(fixture.bundle(contact: "it-support@help.example.com"))
    )
    #expect(try await manager.accept(signed) == .accepted)
    let context = try await manager.enforcementContext(authority: fixture.authority)
    #expect(
      try await provider.administratorContact(enforcementContext: context)?.email
        == "it-support@help.example.com"
    )

    let unverifiedStore = InMemoryPolicyTrustStore()
    let unverifiedManager = PolicyTrustManager(store: unverifiedStore)
    try await unverifiedManager.bootstrap(fixture.bootstrap, authority: fixture.authority)
    var unsigned = try fixture.bundle(contact: "it-support@help.example.com")
    unsigned.signatures[0].signature = administratorContactPlaceholderSignature
    let unsignedCandidate = try TolerantEffectivePolicyEnvelope.decode(JSONEncoder().encode(unsigned))
    await #expect(throws: PolicyTrustManagerError.bundleRejected) {
      try await unverifiedManager.accept(unsignedCandidate)
    }
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await unverifiedManager.enforcementContext(authority: fixture.authority)
    }
  }

  @Test("an absent administrator contact produces no presentation action")
  func absentContactDoesNotProject() async throws {
    let fixture = try AdministratorContactPolicyFixture()
    let store = InMemoryPolicyTrustStore()
    let manager = PolicyTrustManager(store: store)
    let provider = VerifiedPolicyAdministratorContactPresentationProvider(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority)
    let signed = try TolerantEffectivePolicyEnvelope.decode(
      JSONEncoder().encode(fixture.bundle(contact: nil))
    )
    #expect(try await manager.accept(signed) == .accepted)

    let context = try await manager.enforcementContext(authority: fixture.authority)
    #expect(try await provider.administratorContact(enforcementContext: context) == nil)
  }

}

private let administratorContactPlaceholderSignature =
  "lEOTu7dk0Yvn7z4J_sjOFS3A2IxOoehwCcwOM68mLLl0M7yLYt4w3ZPoTxhSRiJL-cDAHgLA2vnCJMDkCsqopA"

private struct AdministratorContactPolicyFixture {
  let instanceID = "00112233-4455-6677-8899-aabbccddeeff"
  let deviceID = "10213243-5465-7687-98a9-bacbdcedfe0f"
  let key = P256.Signing.PrivateKey()
  let authority: PolicyBootstrapAuthority
  let bootstrap: PolicyTrustBootstrapV2

  init() throws {
    let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
    let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
    let deviceKeyFingerprint = Self.digest(Data("active-device-key".utf8))
    authority = PolicyBootstrapAuthority(
      instanceId: instanceID,
      deviceId: deviceID,
      activeDeviceKeyFingerprint: deviceKeyFingerprint,
      deviceAuthorityVersion: 9,
      canonicalOrigin: "https://control.brewmdm.example",
      expectedPolicyKeyEpoch: 3
    )
    var candidate = PolicyTrustBootstrapV2(
      instanceId: instanceID,
      deviceId: deviceID,
      deviceKeyFingerprint: deviceKeyFingerprint,
      deviceAuthorityVersion: 9,
      canonicalOrigin: "https://control.brewmdm.example",
      policyKeyEpoch: 3,
      policyRootPublicKey: publicKey,
      policyRootFingerprint: fingerprint,
      signature: administratorContactPlaceholderSignature
    )
    candidate.signature = try Self.signature(key, for: EffectivePolicyProtocolV2.buildBootstrapBytes(candidate))
    bootstrap = candidate
  }

  func bundle(contact: String?) throws -> EffectivePolicyEnvelopeV2 {
    let payload = EffectivePolicyPayloadV2(
      formulae: EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: []),
      casks: EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: []),
      administratorContact: contact.map(EffectivePolicyEnvelopeV2AdministratorContact.init(email:))
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    var envelope = EffectivePolicyEnvelopeV2(
      instanceId: instanceID,
      deviceId: deviceID,
      baselineRevision: 7,
      effectiveRevision: 11,
      signingKeyEpoch: 3,
      issuedAt: 1_785_753_600,
      payload: payload,
      canonicalPayloadSha256: Self.digest(payloadBytes),
      canonicalPayloadLength: UInt64(payloadBytes.count),
      signatures: [EffectivePolicySignatureV2(
        epoch: 3,
        signature: administratorContactPlaceholderSignature
      )]
    )
    let signedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(envelope)
    envelope.signatures = [EffectivePolicySignatureV2(
      epoch: 3,
      signature: try Self.signature(key, for: signedBytes)
    )]
    return envelope
  }

  private static func signature(_ key: P256.Signing.PrivateKey, for bytes: Data) throws -> String {
    try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
      EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
        try key.signature(for: bytes).rawRepresentation
      )
    )
  }

  private static func digest(_ bytes: Data) -> String {
    EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: bytes)))
  }
}
