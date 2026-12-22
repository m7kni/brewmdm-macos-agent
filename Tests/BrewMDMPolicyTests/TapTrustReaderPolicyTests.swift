import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMPolicy

@Suite("Tap trust reader policy")
struct TapTrustReaderPolicyTests {
  @Test("a signed v12 policy is accepted and survives a restart")
  func acceptsCombinedPolicy() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let candidate = try TolerantEffectivePolicyEnvelope.decode(TapTrustPolicyFixture.v12(fixture))

    #expect(try await manager.accept(candidate) == .accepted)

    let accepted = try #require(await store.validState())
    #expect(accepted.lastKnownGood?.protocolVersion == 12)
    #expect(accepted.lastKnownGood?.localHomebrewWrites == .deny)
    let restored = try VerifiedPolicyStateCodec.decode(VerifiedPolicyStateCodec.encode(accepted))
    #expect(restored == accepted)
    let restarted = PolicyTrustManager(store: PolicyTrustManagerTestStore(record: .valid(restored)))
    #expect(try await restarted.accept(candidate) == .idempotent)
  }

  @Test("a newer signed v11 policy replaces v12, but an older one or an older protocol does not")
  func fallsBackToScriptPolicy() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let combined = try TolerantEffectivePolicyEnvelope.decode(TapTrustPolicyFixture.v12(fixture))
    #expect(try await manager.accept(combined) == .accepted)

    let older = try TolerantEffectivePolicyEnvelope.decode(TapTrustPolicyFixture.v11(fixture, revision: 10))
    await #expect(throws: PolicyTrustManagerError.rollback) { try await manager.accept(older) }
    await #expect(throws: PolicyTrustManagerError.rollback) {
      try await manager.accept(fixture.bundle(effectiveRevision: 13))
    }
    #expect(await store.validState()?.lastKnownGood?.protocolVersion == 12)

    let newer = try TolerantEffectivePolicyEnvelope.decode(TapTrustPolicyFixture.v11(fixture, revision: 12))
    #expect(try await manager.accept(newer) == .accepted)
    #expect(await store.validState()?.lastKnownGood?.protocolVersion == 11)
  }

  @Test("a v12 policy signed by another key is refused")
  func refusesAnotherSigner() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let candidate = try TolerantEffectivePolicyEnvelope.decode(
      TapTrustPolicyFixture.v12(fixture, signedBy: fixture.unrelatedKey)
    )
    await #expect(throws: PolicyTrustManagerError.bundleRejected) { try await manager.accept(candidate) }
    #expect(await store.validState()?.lastKnownGood == nil)
  }
}

/// Signs policies with the production codecs, so a test cannot accept a shape
/// the control plane could not send.
enum TapTrustPolicyFixture {
  static let taps = """
    [{"identity":"acme/tools","remote":"https://github.com/acme/homebrew-tools","sources":["allowed-policy"]},
     {"identity":"acme/vault","remote":"https://git.example.com/acme/vault.git","sources":["delivered-brewfile"]}]
    """

  static func v12(
    _ fixture: PolicyTrustFixture, revision: UInt64 = 11,
    signedBy key: P256.Signing.PrivateKey? = nil
  ) throws -> Data {
    let extra = #","tapTrust":\#(taps),"versionLockProjection":"none""#
    var value = try JSONDecoder().decode(
      EffectivePolicyEnvelopeV12.self, from: unsigned(fixture, version: 12, revision: revision, extra: extra)
    )
    let payload = try EffectivePolicyProtocolV12.canonicalPayload(value.payload)
    value.canonicalPayloadLength = UInt64(payload.count)
    value.canonicalPayloadSha256 = digest(payload)
    let input = try EffectivePolicyProtocolV12.signingInput(value, capabilities: CombinedPolicyV12.readerSet)
    value.signatures = [try signature(key ?? fixture.rootKey, input)]
    return try EffectivePolicyProtocolV12.encode(value, capabilities: CombinedPolicyV12.readerSet)
  }

  static func v11(_ fixture: PolicyTrustFixture, revision: UInt64) throws -> Data {
    var value = try JSONDecoder().decode(
      EffectivePolicyEnvelopeV11.self, from: unsigned(fixture, version: 11, revision: revision, extra: "")
    )
    let payload = try EffectivePolicyProtocolV11.canonicalPayload(value.payload)
    value.canonicalPayloadLength = UInt64(payload.count)
    value.canonicalPayloadSha256 = digest(payload)
    let input = try EffectivePolicyProtocolV11.signingInput(value, capabilities: ScriptAuthorityV3.readerSet)
    value.signatures = [try signature(fixture.rootKey, input)]
    return try EffectivePolicyProtocolV11.encode(value, capabilities: ScriptAuthorityV3.readerSet)
  }

  private static func unsigned(
    _ fixture: PolicyTrustFixture, version: Int, revision: UInt64, extra: String
  ) -> Data {
    Data("""
      {"schemaId":"urn:brewmdm:protocol:effective-policy:v\(version)","protocolVersion":\(version),
       "instanceId":"\(fixture.instanceId)","deviceId":"\(fixture.deviceId)",
       "baselineRevision":7,"effectiveRevision":\(revision),"signingKeyEpoch":3,"issuedAt":1785753600,
       "canonicalPayloadSha256":"","canonicalPayloadLength":0,"signatures":[],
       "payload":{"schemaRevision":"brewmdm.effective-policy/v\(version)",
         "formulae":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
         "casks":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
         "localHomebrewWrites":"deny"\(extra)}}
      """.utf8)
  }

  private static func signature(_ key: P256.Signing.PrivateKey, _ input: Data) throws -> EffectivePolicySignatureV2 {
    EffectivePolicySignatureV2(epoch: 3, signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
      EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.signature(for: input).rawRepresentation)
    ))
  }

  private static func digest(_ data: Data) -> String {
    EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
  }
}
