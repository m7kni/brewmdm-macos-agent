import BrewMDMMacOSProcess
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMPolicy

@Suite("managed tap trust convergence")
struct ManagedTapTrustConvergenceTests {
    @Test("a v12 policy is applied and reported in signed order with keys the server can check")
    func reportsAppliedTaps() async throws {
        let mac = try ConvergenceMac(policy: .combined, outcome: .verified(["acme/vault"]))
        await mac.converge()
        #expect(mac.requested == [["acme/tools", "acme/vault"]])
        let report = try #require(mac.reports.first)
        #expect(report.state == .verified)
        #expect(report.appliedTaps?.map(\.remote) == ["https://git.example.com/acme/vault.git"])
        #expect(report.policyIdentity.authenticatedEnvelopeDigest == mac.policy.authenticatedEnvelopeDigest)
        #expect(report.policyIdentity.effectiveRevision == 14)
        #expect(mac.reports.count == 1)
        #expect(mac.discards == 0)
    }

    @Test("an unavailable store claims no taps, and a deferred cycle says nothing")
    func reportsUnavailable() async throws {
        let unavailable = try ConvergenceMac(policy: .combined, outcome: .unavailable)
        await unavailable.converge()
        #expect(unavailable.reports.map(\.state) == [.unavailable])
        #expect(unavailable.reports.first?.appliedTaps == nil)

        let deferred = try ConvergenceMac(policy: .combined, outcome: .deferred)
        await deferred.converge()
        #expect(deferred.reports.isEmpty)
    }

    @Test("a v11 policy asks for no taps and reports nothing")
    func withdrawsOnScriptPolicy() async throws {
        let mac = try ConvergenceMac(policy: .scripts, outcome: .verified([]))
        await mac.converge()
        #expect(mac.requested == [[]])
        #expect(mac.reports.isEmpty)
        #expect(mac.discards == 1)
    }

    @Test("an enrolment that changes while Homebrew runs is not reported for")
    func refusesChangedEnrolment() async throws {
        let mac = try ConvergenceMac(policy: .combined, outcome: .verified(["acme/tools"]), enrolmentChanges: true)
        await mac.converge()
        #expect(mac.requested.count == 1)
        #expect(mac.reports.isEmpty)
    }
}

private final class ConvergenceMac: Sendable {
    enum Policy { case combined, scripts }

    private struct State {
        var requested: [[String]] = []
        var reports: [TapTrustApplicationReportV2] = []
        var discards = 0
        var reads = 0
    }

    private static let instanceID = "10000000-0000-4000-8000-000000000001"
    private static let deviceID = "20000000-0000-4000-8000-000000000002"
    let policy: VerifiedPolicyLastKnownGood
    private let outcome: ManagedTapTrustOutcome
    private let enrolmentChanges: Bool
    private let state = Mutex(State())

    init(policy kind: Policy, outcome: ManagedTapTrustOutcome, enrolmentChanges: Bool = false) throws {
        self.outcome = outcome
        self.enrolmentChanges = enrolmentChanges
        let key = P256.Signing.PrivateKey()
        let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
        let trust = PolicyPinnedTrustV2(
            instanceId: Self.instanceID, deviceId: Self.deviceID, policyKeyEpoch: 1,
            policyRootPublicKey: publicKey, policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
        )
        let bytes = try kind == .combined ? Self.combined(key) : Self.scripts(key)
        let accepted = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: trust, candidate: TolerantEffectivePolicyEnvelope.decode(bytes)
        )
        // Read it back from its stored form, as the daemon does after a restart.
        let restored = try VerifiedPolicyStateCodec.decode(VerifiedPolicyStateCodec.encode(accepted))
        policy = try #require(restored.lastKnownGood)
    }

    var requested: [[String]] { state.withLock { $0.requested } }
    var reports: [TapTrustApplicationReportV2] { state.withLock { $0.reports } }
    var discards: Int { state.withLock { $0.discards } }

    func converge() async {
        await ManagedTapTrustConvergence(
            accepted: {
                let reads = self.state.withLock { $0.reads += 1; return $0.reads }
                let changed = self.enrolmentChanges && reads > 1
                let generation = "30000000-0000-4000-8000-00000000000\(changed ? 4 : 3)"
                return .init(
                    enrolment: D8EnrolmentBinding(
                        instanceId: Self.instanceID, deviceId: Self.deviceID,
                        enrolmentId: generation, authenticationGeneration: generation
                    ),
                    policy: self.policy
                )
            },
            reconcile: { entries in
                self.state.withLock { $0.requested.append(entries.map(\.identity)) }
                return self.outcome
            },
            deliver: { report in self.state.withLock { $0.reports.append(report) } },
            discard: { self.state.withLock { $0.discards += 1 } },
            now: { UInt64(Date().timeIntervalSince1970) }
        ).converge()
    }

    private static func raw(version: Int, extra: String) -> Data {
        Data("""
        {"schemaId":"urn:brewmdm:protocol:effective-policy:v\(version)","protocolVersion":\(version),
         "instanceId":"\(instanceID)","deviceId":"\(deviceID)",
         "baselineRevision":11,"effectiveRevision":14,"signingKeyEpoch":1,"issuedAt":1785753600,
         "canonicalPayloadSha256":"","canonicalPayloadLength":0,"signatures":[],
         "payload":{"schemaRevision":"brewmdm.effective-policy/v\(version)",
           "formulae":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
           "casks":{"admission":"open","allowed":[],"required":[],"prohibited":[]}\(extra)}}
        """.utf8)
    }

    private static func combined(_ key: P256.Signing.PrivateKey) throws -> Data {
        let extra = #"""
        ,"versionLockProjection":"none","tapTrust":[
          {"identity":"acme/tools","remote":"https://github.com/acme/homebrew-tools","sources":["allowed-policy"]},
          {"identity":"acme/vault","remote":"https://git.example.com/acme/vault.git","sources":["allowed-policy"]}]
        """#
        var value = try JSONDecoder().decode(EffectivePolicyEnvelopeV12.self, from: raw(version: 12, extra: extra))
        let payload = try EffectivePolicyProtocolV12.canonicalPayload(value.payload)
        value.canonicalPayloadLength = UInt64(payload.count)
        value.canonicalPayloadSha256 = digest(payload)
        let input = try EffectivePolicyProtocolV12.signingInput(value, capabilities: CombinedPolicyV12.readerSet)
        value.signatures = [try signature(key, input)]
        return try EffectivePolicyProtocolV12.encode(value, capabilities: CombinedPolicyV12.readerSet)
    }

    private static func scripts(_ key: P256.Signing.PrivateKey) throws -> Data {
        var value = try JSONDecoder().decode(EffectivePolicyEnvelopeV11.self, from: raw(version: 11, extra: ""))
        let payload = try EffectivePolicyProtocolV11.canonicalPayload(value.payload)
        value.canonicalPayloadLength = UInt64(payload.count)
        value.canonicalPayloadSha256 = digest(payload)
        let input = try EffectivePolicyProtocolV11.signingInput(value, capabilities: ScriptAuthorityV3.readerSet)
        value.signatures = [try signature(key, input)]
        return try EffectivePolicyProtocolV11.encode(value, capabilities: ScriptAuthorityV3.readerSet)
    }

    private static func digest(_ data: Data) -> String {
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
    }

    private static func signature(_ key: P256.Signing.PrivateKey, _ input: Data) throws -> EffectivePolicySignatureV2 {
        EffectivePolicySignatureV2(epoch: 1, signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.signature(for: input).rawRepresentation)
        ))
    }
}
