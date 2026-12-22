import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMDaemon

/// macos-agent #665: "no policy assigned" and "policy could not be verified"
/// leave the same trust-only record, so the latest answer tells them apart.
@Suite("daemon policy state")
struct BrewMDMDaemonPolicyStateTests {
    @Test("stored trust alone reads as unassigned only while that is the latest answer")
    func trustOnlyFollowsLatestAnswer() throws {
        let store = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let trustOnly = PolicyTrustStoreRecord.valid(try StateFixture().trustOnly)
        #expect(store.policyState(stored: trustOnly) == .unverified)

        store.recordPolicyRefresh(failure: .noPolicyAssigned)
        #expect(store.policyState(stored: trustOnly) == .notAssigned)

        for unanswered in [PolicyRefreshError.unavailable, .cancelled] {
            store.recordPolicyRefresh(failure: unanswered)
            #expect(store.policyState(stored: trustOnly) == .notAssigned)
        }

        for refused in [PolicyRefreshError.responseRejected, .stateUnavailable, .authorityChanged] {
            store.recordPolicyRefresh(failure: .noPolicyAssigned)
            store.recordPolicyRefresh(failure: refused)
            #expect(store.policyState(stored: trustOnly) == .unverified)
        }
    }

    @Test("a missing, damaged or unreadable record is never reported as unassigned")
    func unusableRecordIsUnverified() {
        let store = BrewMDMDaemonStatusStore(operationProjection: { nil })
        store.recordPolicyRefresh(failure: .noPolicyAssigned)
        #expect(store.policyState(stored: .absent) == .unverified)
        #expect(store.policyState(stored: .corrupt) == .unverified)
        #expect(store.policyState(stored: nil) == .unverified)
    }

    @Test("a stored verified policy is active whatever the latest answer was")
    func verifiedPolicyIsActive() throws {
        let store = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let active = PolicyTrustStoreRecord.valid(try StateFixture().lastKnownGood)
        #expect(store.policyState(stored: active) == .active)
        store.recordPolicyRefresh(failure: .noPolicyAssigned)
        #expect(store.policyState(stored: active) == .active)
    }
}

/// One device's trust, and a policy signed by a throwaway key.
private struct StateFixture {
    let trustOnly: VerifiedPolicyState
    let lastKnownGood: VerifiedPolicyState

    init() throws {
        let key = P256.Signing.PrivateKey()
        func encode(_ data: Data) -> String { EffectivePolicyProtocolV2.encodeCanonicalBase64URL(data) }
        func sign(_ data: Data) throws -> String {
            try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                encode(try key.signature(for: data).rawRepresentation)
            )
        }
        let root = encode(key.publicKey.x963Representation)
        let pinned = PolicyPinnedTrustV2(
            instanceId: "20000000-0000-4000-8000-000000000002",
            deviceId: "30000000-0000-4000-8000-000000000003",
            policyKeyEpoch: 7,
            policyRootPublicKey: root,
            policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(root)
        )
        let open = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
        let payload = EffectivePolicyPayloadV2(formulae: open, casks: open)
        let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
        var envelope = EffectivePolicyEnvelopeV2(
            instanceId: pinned.instanceId,
            deviceId: pinned.deviceId,
            baselineRevision: 11,
            effectiveRevision: 13,
            signingKeyEpoch: pinned.policyKeyEpoch,
            issuedAt: 1_800_000_000,
            payload: payload,
            canonicalPayloadSha256: encode(Data(SHA256.hash(data: payloadBytes))),
            canonicalPayloadLength: UInt64(payloadBytes.count),
            signatures: [
                EffectivePolicySignatureV2(epoch: pinned.policyKeyEpoch, signature: try sign(Data())),
            ]
        )
        envelope.signatures[0].signature = try sign(EffectivePolicyProtocolV2.buildSignedBytes(envelope))
        trustOnly = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: pinned)
        lastKnownGood = try VerifiedPolicyStateCodec.makeLastKnownGood(pinnedTrust: pinned, envelope: envelope)
    }
}
