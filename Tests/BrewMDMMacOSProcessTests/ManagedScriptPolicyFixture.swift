import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation

/// A signed v2 policy at a chosen revision, which starts the containment tests' store.
struct ScriptPolicyFixture: Sendable {
    let state: VerifiedPolicyState
    let authority: PolicyBootstrapAuthority
    let envelope: EffectivePolicyEnvelopeV2
}

func managedScriptPolicy(
    privateKey: P256.Signing.PrivateKey, revision: UInt64
) throws -> ScriptPolicyFixture {
    let openRules = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
    let payload = EffectivePolicyPayloadV2(
        formulae: openRules, casks: openRules, forbiddenLicences: nil, allowedTaps: nil
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(privateKey.publicKey.x963Representation)
    let pinnedTrust = PolicyPinnedTrustV2(
        instanceId: "20000000-0000-4000-8000-000000000002",
        deviceId: "30000000-0000-4000-8000-000000000003",
        policyKeyEpoch: 7,
        policyRootPublicKey: publicKey,
        policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
    )
    var envelope = EffectivePolicyEnvelopeV2(
        instanceId: pinnedTrust.instanceId,
        deviceId: pinnedTrust.deviceId,
        baselineRevision: 11,
        effectiveRevision: revision,
        signingKeyEpoch: pinnedTrust.policyKeyEpoch,
        issuedAt: 1_800_000_000 + revision,
        payload: payload,
        canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: payloadBytes))
        ),
        canonicalPayloadLength: UInt64(payloadBytes.count),
        signatures: [
            EffectivePolicySignatureV2(
                epoch: pinnedTrust.policyKeyEpoch,
                signature: try normalisedSignature(privateKey.signature(for: Data()))
            ),
        ]
    )
    envelope.signatures[0].signature = try normalisedSignature(
        privateKey.signature(for: EffectivePolicyProtocolV2.buildSignedBytes(envelope))
    )
    let state = try VerifiedPolicyStateCodec.makeLastKnownGood(pinnedTrust: pinnedTrust, envelope: envelope)
    return ScriptPolicyFixture(
        state: state,
        authority: PolicyBootstrapAuthority(
            instanceId: pinnedTrust.instanceId,
            deviceId: pinnedTrust.deviceId,
            activeDeviceKeyFingerprint: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                Data(repeating: 0x44, count: EffectivePolicyV2Generated.payloadDigestBytes)
            ),
            deviceAuthorityVersion: 1,
            canonicalOrigin: "https://control.brewmdm.example",
            expectedPolicyKeyEpoch: pinnedTrust.policyKeyEpoch
        ),
        envelope: envelope
    )
}

private func normalisedSignature(_ signature: P256.Signing.ECDSASignature) throws -> String {
    try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(signature.rawRepresentation)
    )
}
