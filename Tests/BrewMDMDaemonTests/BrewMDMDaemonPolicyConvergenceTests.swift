import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon startup policy convergence")
struct BrewMDMDaemonPolicyConvergenceTests {
    @Test("a no-policy refresh attempt converges without retry")
    func noAssignedPolicyConvergesWithoutRetry() async {
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let logger = EndpointLogRecorder()
        let attempts = AttemptRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: statusStore,
            logger: logger
        )

        let outcome = await convergence.run {
            await attempts.record()
            return BrewMDMDaemonPolicyConvergence.refreshAttempt(for: .noPolicyAssigned)
        }

        #expect(outcome == .converged(policyAssigned: false))
        #expect(await attempts.count == 1)
        #expect(logger.records.map(\.message) == [
            "event=policy-reconciliation-attempt",
            "event=policy-converged cause=no-policy-assigned",
        ])
    }

    @Test("stale different-instance trust records its authority-change cause after retry exhaustion")
    func staleDifferentInstanceTrustTerminatesWithAuthorityChanged() async throws {
        let stale = try PolicyAuthorityFixture(
            instanceId: "123e4567-e89b-42d3-a456-426614174000",
            deviceId: "123e4567-e89b-42d3-a456-426614174001"
        )
        let presentingAuthority = PolicyAuthorityFixture.authority(
            instanceId: "223e4567-e89b-42d3-a456-426614174000",
            deviceId: "223e4567-e89b-42d3-a456-426614174001"
        )
        let store = InMemoryPolicyTrustStore()
        try await PolicyTrustManager(store: store).bootstrap(
            stale.bootstrap,
            authority: stale.authority
        )
        let transport = UnavailableBootstrapTransport()
        let refresh = PolicyRefreshClient(
            sessionAcquirer: StaticPolicySessionAcquirer(),
            transport: transport,
            store: store
        )
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let logger = EndpointLogRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: statusStore,
            logger: logger,
            sleep: { _ in }
        )

        let outcome = await convergence.run {
            do {
                _ = try await refresh.refresh(authority: presentingAuthority)
                return .converged(policyAssigned: true)
            } catch let error as PolicyRefreshError {
                return BrewMDMDaemonPolicyConvergence.refreshAttempt(for: error)
            } catch {
                return .terminalFailure(.policyTrustUnavailable)
            }
        }

        #expect(outcome == .notConverging)
        #expect(await transport.bootstrapRequests == Int(
            DaemonRuntimeLimitsV1.policyRefreshMaximumAttempts
        ))
        #expect(statusStore.daemonStatus().state == .enrolledNotConverging)
        #expect(statusStore.daemonStatus().blockingReason == .policyAuthorityChanged)
        #expect(logger.records.last == BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .convergenceBlocked,
            cause: .policyAuthorityChanged
        ))
    }

    @Test("a changed policy authority reaches its distinct recorded terminal reason")
    func differentControlPlaneTrustStateTerminates() async throws {
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let attempts = AttemptRecorder()
        let sleeps = SleepRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: statusStore,
            jitter: { _ in 0 },
            sleep: { await sleeps.record($0) }
        )
        let mappedAttempt = BrewMDMDaemonPolicyConvergence.refreshAttempt(
            for: .authorityChanged
        )

        let outcome = await convergence.run {
            await attempts.record()
            return mappedAttempt
        }

        #expect(outcome == .notConverging)
        #expect(await attempts.count == Int(DaemonRuntimeLimitsV1.policyRefreshMaximumAttempts))
        #expect(await sleeps.values == [
            UInt64(DaemonRuntimeLimitsV1.policyRefreshRetryBaseSeconds),
            UInt64(DaemonRuntimeLimitsV1.policyRefreshRetryMaximumSeconds),
        ])
        #expect(statusStore.daemonStatus().state == .enrolledNotConverging)
        #expect(statusStore.daemonStatus().blockingReason == .policyAuthorityChanged)
    }

    @Test("retryable policy refresh backs off and stops at the generated attempt cap")
    func retryableRefreshIsBounded() async throws {
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let attempts = AttemptRecorder()
        let sleeps = SleepRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: statusStore,
            jitter: { _ in 0 },
            sleep: { await sleeps.record($0) }
        )

        let outcome = await convergence.run {
            await attempts.record()
            return .retryableFailure(.policyTrustUnavailable)
        }

        #expect(outcome == .notConverging)
        #expect(await attempts.count == Int(DaemonRuntimeLimitsV1.policyRefreshMaximumAttempts))
        #expect(await sleeps.values == [
            UInt64(DaemonRuntimeLimitsV1.policyRefreshRetryBaseSeconds),
            UInt64(DaemonRuntimeLimitsV1.policyRefreshRetryMaximumSeconds),
        ])
        #expect(statusStore.daemonStatus().blockingReason == .policyTrustUnavailable)
    }

    @Test("policy retry draws independently inside the generated cap")
    func spreadPolicyRetries() async {
        let sleeps = SleepRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            jitter: { $0 },
            sleep: { await sleeps.record($0) }
        )
        let outcome = await convergence.run { .retryableFailure(.policyTrustUnavailable) }
        #expect(outcome == .notConverging)
        #expect(await sleeps.values == [6, 8])
    }

    @Test("a waiting report shows in the status until the server accepts it")
    func waitingReportShowsInStatus() {
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        statusStore.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))

        #expect(statusStore.recordReportWaiting(true))
        #expect(!statusStore.recordReportWaiting(true))
        statusStore.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        #expect(statusStore.daemonStatus().blockingReason == .reportDeliveryWaiting)

        #expect(statusStore.recordReportWaiting(false))
        #expect(statusStore.daemonStatus().state == .enrolled)
    }

    @Test("a policy fault stays visible until a refresh gets an answer", arguments: [
        BrewMDMDaemonBlockingReason.policyTrustUnavailable, .policyAuthorityChanged,
    ])
    func policyFaultOutlivesRuntimeStart(reason: BrewMDMDaemonBlockingReason) throws {
        for answer in [nil, PolicyRefreshError.noPolicyAssigned] {
            let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
            statusStore.update(try .notConverging(reason: reason))

            // The runtime starts, then inventory fails and recovers.
            statusStore.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
            #expect(statusStore.daemonStatus().blockingReason == reason)
            statusStore.update(try .notConverging(reason: .inventoryPublicationUnavailable))
            #expect(statusStore.daemonStatus().blockingReason == .inventoryPublicationUnavailable)
            statusStore.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
            #expect(statusStore.daemonStatus().blockingReason == reason)

            // No answer, and an answer that was refused, both leave the fault standing.
            for failure in [PolicyRefreshError.unavailable, .responseRejected] {
                statusStore.recordPolicyRefresh(failure: failure)
                #expect(statusStore.daemonStatus().state == .enrolledNotConverging)
                #expect(statusStore.daemonStatus().blockingReason == reason)
            }
            statusStore.recordPolicyRefresh(failure: answer)
            #expect(statusStore.daemonStatus().state == .enrolled)
            #expect(statusStore.daemonStatus().blockingReason == nil)
        }
    }

    @Test("unavailable policy state keeps its bounded logging cause while presenting trust unavailable")
    func unavailablePolicyStateLogsItsCause() async throws {
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let logger = EndpointLogRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: statusStore,
            logger: logger
        )

        let outcome = await convergence.run {
            BrewMDMDaemonPolicyConvergence.refreshAttempt(for: .stateUnavailable)
        }

        #expect(outcome == .notConverging)
        #expect(statusStore.daemonStatus().blockingReason == .policyTrustUnavailable)
        #expect(Array(logger.records.suffix(2)) == [
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .policyReconciliationRefused,
                cause: .stateUnavailable
            ),
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .convergenceBlocked,
                cause: .stateUnavailable
            ),
        ])
    }

    @Test("rejected policy response keeps its bounded logging cause while presenting trust unavailable")
    func rejectedPolicyResponseLogsItsCause() async throws {
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let logger = EndpointLogRecorder()
        let convergence = BrewMDMDaemonPolicyConvergence(
            statusUpdater: statusStore,
            logger: logger
        )

        let outcome = await convergence.run {
            BrewMDMDaemonPolicyConvergence.refreshAttempt(for: .responseRejected)
        }

        #expect(outcome == .notConverging)
        #expect(statusStore.daemonStatus().blockingReason == .policyTrustUnavailable)
        #expect(Array(logger.records.suffix(2)) == [
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .policyReconciliationRefused,
                cause: .responseRejected
            ),
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .convergenceBlocked,
                cause: .responseRejected
            ),
        ])
    }
}

private actor AttemptRecorder {
    private(set) var count = 0

    func record() { count += 1 }
}

private actor SleepRecorder {
    private(set) var values: [UInt64] = []

    func record(_ seconds: UInt64) { values.append(seconds) }
}

private actor StaticPolicySessionAcquirer: DeviceSessionAcquiring {
    func acquireSession() throws -> DeviceSessionCredential {
        try DeviceSessionCredential(bytes: Data(0 ..< 32))
    }
}

private actor UnavailableBootstrapTransport: PolicyHTTPTransport {
    private(set) var bootstrapRequests = 0

    func policyTrustBootstrap(
        credential _: DeviceSessionCredential
    ) throws -> AgentHTTPResponse {
        bootstrapRequests += 1
        return AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
    }

    func effectivePolicy(
        credential _: DeviceSessionCredential
    ) throws -> AgentHTTPResponse {
        fatalError("stale different-instance trust must reconcile before effective policy")
    }
}

private struct PolicyAuthorityFixture {
    let authority: PolicyBootstrapAuthority
    let bootstrap: PolicyTrustBootstrapV2

    init(instanceId: String, deviceId: String) throws {
        let rootKey = P256.Signing.PrivateKey()
        authority = Self.authority(instanceId: instanceId, deviceId: deviceId)
        let rootPublicKey = Self.encode(rootKey.publicKey.x963Representation)
        let rootFingerprint = try EffectivePolicyProtocolV2.keyFingerprint(rootPublicKey)
        var bootstrap = PolicyTrustBootstrapV2(
            instanceId: instanceId,
            deviceId: deviceId,
            deviceKeyFingerprint: Self.deviceKeyFingerprint,
            deviceAuthorityVersion: 9,
            canonicalOrigin: "https://control.brewmdm.example",
            policyKeyEpoch: 3,
            policyRootPublicKey: rootPublicKey,
            policyRootFingerprint: rootFingerprint,
            signature: Self.placeholderSignature
        )
        bootstrap.signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            Self.encode(try rootKey.signature(
                for: EffectivePolicyProtocolV2.buildBootstrapBytes(bootstrap)
            ).rawRepresentation)
        )
        self.bootstrap = bootstrap
    }

    static func authority(instanceId: String, deviceId: String) -> PolicyBootstrapAuthority {
        PolicyBootstrapAuthority(
            instanceId: instanceId,
            deviceId: deviceId,
            activeDeviceKeyFingerprint: deviceKeyFingerprint,
            deviceAuthorityVersion: 9,
            canonicalOrigin: "https://control.brewmdm.example",
            expectedPolicyKeyEpoch: 3
        )
    }

    private static let deviceKeyFingerprint = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: Data("active-device-key".utf8)))
    )
    private static let placeholderSignature =
        "lEOTu7dk0Yvn7z4J_sjOFS3A2IxOoehwCcwOM68mLLl0M7yLYt4w3ZPoTxhSRiJL-cDAHgLA2vnCJMDkCsqopA"

    private static func encode(_ data: Data) -> String {
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(data)
    }
}
