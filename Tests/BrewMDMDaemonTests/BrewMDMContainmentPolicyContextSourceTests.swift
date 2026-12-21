import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("Containment policy context source")
struct BrewMDMContainmentPolicyContextSourceTests {
    @Test("a readable policy is used and the control plane is not asked")
    func readablePolicyIsUsedAsItIs() async throws {
        let cached = try await contextForInstance("11111111-1111-4111-8111-111111111111")
        let counts = SourceCallCounts()
        let source = BrewMDMContainmentPolicyContextSource(
            cached: { await counts.cached(); return cached },
            refresh: { await counts.refresh() },
            openDefault: { await counts.openDefault(); throw SourceTestError.unexpected }
        )

        let context = try await source.enforcementContext()

        #expect(context.instanceId == cached.instanceId)
        #expect(await counts.snapshot() == SourceCallCounts.Snapshot(cached: 1, refresh: 0, openDefault: 0))
    }

    @Test("no policy assigned opens the device and is asked once")
    func noPolicyAssignedOpensTheDevice() async throws {
        let open = try await contextForInstance("22222222-2222-4222-8222-222222222222")
        let counts = SourceCallCounts()
        let source = BrewMDMContainmentPolicyContextSource(
            cached: { await counts.cached(); throw PolicyTrustManagerError.stateUnavailable },
            refresh: { await counts.refresh(); throw PolicyRefreshError.noPolicyAssigned },
            openDefault: { await counts.openDefault(); return open }
        )

        let first = try await source.enforcementContext()
        let second = try await source.enforcementContext()

        #expect(first.instanceId == open.instanceId)
        #expect(second.instanceId == open.instanceId)
        #expect(await counts.snapshot() == SourceCallCounts.Snapshot(cached: 2, refresh: 1, openDefault: 2))
    }

    @Test("an unreachable control plane, a rejected response or a damaged store stay refused")
    func otherFailuresStayRefused() async throws {
        for refreshFailure in [
            PolicyRefreshError.unavailable, .responseRejected, .stateUnavailable, .authorityChanged,
        ] {
            let counts = SourceCallCounts()
            let source = BrewMDMContainmentPolicyContextSource(
                cached: { await counts.cached(); throw PolicyTrustManagerError.stateUnavailable },
                refresh: { await counts.refresh(); throw refreshFailure },
                openDefault: { await counts.openDefault(); throw SourceTestError.unexpected }
            )

            await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
                try await source.enforcementContext()
            }
            #expect(await counts.snapshot().openDefault == 0)
        }
    }

    @Test("a refresh that delivers a policy is read back instead of opening the device")
    func refreshedPolicyWins() async throws {
        let refreshed = try await contextForInstance("33333333-3333-4333-8333-333333333333")
        let counts = SourceCallCounts()
        let source = BrewMDMContainmentPolicyContextSource(
            cached: {
                let calls = await counts.cached()
                if calls == 1 { throw PolicyTrustManagerError.stateUnavailable }
                return refreshed
            },
            refresh: { await counts.refresh() },
            openDefault: { await counts.openDefault(); throw SourceTestError.unexpected }
        )

        let context = try await source.enforcementContext()

        #expect(context.instanceId == refreshed.instanceId)
        #expect(await counts.snapshot() == SourceCallCounts.Snapshot(cached: 2, refresh: 1, openDefault: 0))
    }

    @Test("the scheduled refresh tolerates only no policy assigned, and only with no policy held")
    func scheduledRefreshToleratesOnlyNoPolicyAssigned() async throws {
        let tolerant = BrewMDMContainmentPolicyContextSource.refreshTolerating(
            noPolicyAssigned: { throw PolicyRefreshError.noPolicyAssigned },
            holdsPolicy: { false }
        )
        try await tolerant()

        let refusing = BrewMDMContainmentPolicyContextSource.refreshTolerating(
            noPolicyAssigned: { throw PolicyRefreshError.unavailable },
            holdsPolicy: { false }
        )
        await #expect(throws: PolicyRefreshError.unavailable) { try await refusing() }
    }

    @Test("a stored policy keeps the scheduled refresh refusing when no policy is assigned")
    func storedPolicyKeepsScheduledRefreshRefusing() async throws {
        // The scheduled run reconciles required and prohibited packages. A policy
        // still cached on the device must not be enforced after the server says
        // none is assigned, so the refresh refuses unless trust is all it holds.
        let refresh = BrewMDMContainmentPolicyContextSource.refreshTolerating(
            noPolicyAssigned: { throw PolicyRefreshError.noPolicyAssigned }
        )

        await #expect(throws: PolicyRefreshError.noPolicyAssigned) { try await refresh() }
    }
}

private enum SourceTestError: Error { case unexpected }

private actor SourceCallCounts {
    struct Snapshot: Equatable {
        var cached = 0
        var refresh = 0
        var openDefault = 0
    }

    private var values = Snapshot()

    @discardableResult
    func cached() -> Int {
        values.cached += 1
        return values.cached
    }

    func refresh() { values.refresh += 1 }

    func openDefault() { values.openDefault += 1 }

    func snapshot() -> Snapshot { values }
}

/// A real open default context, minted from verified trust and no policy, whose
/// instance tells the cases apart.
private func contextForInstance(_ instanceId: String) async throws -> PolicyEnforcementContext {
    let deviceId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    let key = P256.Signing.PrivateKey()
    let root = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
    let pinned = PolicyPinnedTrustV2(
        instanceId: instanceId,
        deviceId: deviceId,
        policyKeyEpoch: 1,
        policyRootPublicKey: root,
        policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(root)
    )
    let store = try InMemoryPolicyTrustStore(
        initialState: VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: pinned)
    )
    return try await PolicyTrustManager(store: store).openDefaultEnforcementContext(
        authority: PolicyBootstrapAuthority(
            instanceId: instanceId,
            deviceId: deviceId,
            activeDeviceKeyFingerprint: root,
            deviceAuthorityVersion: 1,
            canonicalOrigin: "https://control.brewmdm.example",
            expectedPolicyKeyEpoch: 1
        )
    )
}
