import BrewMDMProtocol
import CryptoKit
import Foundation

/// A harmless administrator assignment, or attribute assignment, under the
/// fixture store's ephemeral policy key.
enum ManagedScriptOnlineFixture {
    static func response(
        key: P256.Signing.PrivateKey, issued: UInt64, revision: UInt64, recurring: Bool, attribute: Bool = false,
        combined: Bool = false
    ) throws -> Data {
        let schedule = attribute ? #"{"kind":"recurring","intervalSeconds":900}"#
            : recurring ? #"{"kind":"recurring","intervalSeconds":300}"# : #"{"kind":"once"}"#
        let purpose = attribute
            ? #""purpose":"attribute","attribute":{"definitionId":"50000000-0000-4000-8000-000000000005","valueType":"string"},"#
            : #""purpose":"admin","#
        let raw = """
        {"schemaId":"urn:brewmdm:protocol:effective-policy:v11","protocolVersion":11,
         "instanceId":"20000000-0000-4000-8000-000000000002","deviceId":"30000000-0000-4000-8000-000000000003",
         "baselineRevision":11,"effectiveRevision":\(revision),"signingKeyEpoch":7,"issuedAt":\(issued),
         "canonicalPayloadSha256":"","canonicalPayloadLength":0,"signatures":[],
         "payload":{"schemaRevision":"brewmdm.effective-policy/v11",
           "formulae":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
           "casks":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
           "managedScripts":[{"scriptId":"10000000-0000-4000-8000-000000000001",
            "sourceId":"10000000-0000-4000-8000-000000000001","scriptRevision":7,\(purpose)
            "interpreter":"zsh","executionContext":"daemon-non-root","body":"exit 0","schedule":\(schedule),
            "runLimits":{"timeoutMilliseconds":1000,"outputBytesPerStream":128},
            "trigger":"assignment","expiresAt":\(issued + 3600)}]}}
        """
        if combined { return try combinedResponse(raw, key: key) }
        var value = try JSONDecoder().decode(EffectivePolicyEnvelopeV11.self, from: Data(raw.utf8))
        let payload = try EffectivePolicyProtocolV11.canonicalPayload(value.payload)
        value.canonicalPayloadLength = UInt64(payload.count)
        value.canonicalPayloadSha256 = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: payload)))
        let input = try EffectivePolicyProtocolV11.signingInput(value, capabilities: ScriptAuthorityV3.readerSet)
        let signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.signature(for: input).rawRepresentation)
        )
        value.signatures = [EffectivePolicySignatureV2(epoch: 7, signature: signature)]
        return try EffectivePolicyProtocolV11.encode(value, capabilities: ScriptAuthorityV3.readerSet)
    }

    /// The same assignment in the policy that also carries managed taps.
    private static func combinedResponse(_ scripts: String, key: P256.Signing.PrivateKey) throws -> Data {
        let raw = scripts
            .replacingOccurrences(of: "effective-policy:v11", with: "effective-policy:v12")
            .replacingOccurrences(of: "effective-policy/v11", with: "effective-policy/v12")
            .replacingOccurrences(of: #""protocolVersion":11"#, with: #""protocolVersion":12"#)
            .replacingOccurrences(
                of: #""managedScripts":"#, with: #""tapTrust":[],"versionLockProjection":"none","managedScripts":"#
            )
        var value = try JSONDecoder().decode(EffectivePolicyEnvelopeV12.self, from: Data(raw.utf8))
        let payload = try EffectivePolicyProtocolV12.canonicalPayload(value.payload)
        value.canonicalPayloadLength = UInt64(payload.count)
        value.canonicalPayloadSha256 = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: payload)))
        let input = try EffectivePolicyProtocolV12.signingInput(value, capabilities: CombinedPolicyV12.readerSet)
        let signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.signature(for: input).rawRepresentation)
        )
        value.signatures = [EffectivePolicySignatureV2(epoch: 7, signature: signature)]
        return try EffectivePolicyProtocolV12.encode(value, capabilities: CombinedPolicyV12.readerSet)
    }
}
