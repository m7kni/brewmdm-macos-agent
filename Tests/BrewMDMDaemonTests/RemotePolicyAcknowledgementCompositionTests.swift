import BrewMDMDeviceIdentity
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import CryptoKit
import Darwin
import Foundation
import Testing

@Suite("running-daemon policy acknowledgement composition")
struct RemotePolicyAcknowledgementCompositionTests {
    @Test("a real worker refresh journals and delivers once, then deduplicates")
    func workerUsesRealPolicyRefreshAndAcknowledgementReporter() async throws {
        let fixture = try RemotePolicyFixture(effectiveRevision: 41)
        let store = InMemoryPolicyTrustStore()
        try await PolicyTrustManager(store: store).bootstrap(
            fixture.bootstrap,
            authority: fixture.authority
        )
        let journal = InMemoryPolicyApplicationAcknowledgementJournal()
        let events = RemotePolicyEvents()
        let deliveryLogs = RemotePolicyDeliveryLogs()
        let transport = RemotePolicyTransport(
            effectivePolicy: try JSONEncoder().encode(fixture.envelope),
            acknowledgementResponse: .success(Self.validAcknowledgementReceipt),
            events: events
        )
        let sessions = RemotePolicySessions()
        let reporter = PolicyApplicationAcknowledgementReporter(
            sessionAcquirer: sessions,
            transport: transport,
            journal: journal,
            acknowledgementID: { "123e4567-e89b-42d3-a456-426614174041" },
            logger: { deliveryLogs.record($0) }
        )
        let refresher = RealWorkerPolicyRefresher(
            client: PolicyRefreshClient(
                sessionAcquirer: sessions,
                transport: transport,
                store: store,
                acknowledgementReporter: reporter
            ),
            authority: fixture.authority
        )
        let directory = try makeRemotePolicyWorkerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = makeRemotePolicyWorker(
            directory: directory,
            refresher: refresher,
            events: events
        )

        #expect(await worker.runCycle() == .immediateRepoll)
        #expect(await worker.runCycle() == .immediateRepoll)

        #expect(await events.values == ["effective-policy", "acknowledgement", "offer-poll", "effective-policy", "offer-poll"])
        #expect(await transport.acknowledgementRevisions == [41])
        #expect(await journal.pending().isEmpty)
        #expect(deliveryLogs.values == [.delivered])
        #expect(await sessions.count == 3)
        #expect(try await PolicyTrustManager(store: store)
            .enforcementContext(authority: fixture.authority).effectiveRevision == 41)
    }

    @Test("a worker acknowledgement delivery failure leaves the real journal pending")
    func workerRetainsPendingAcknowledgementAfterDeliveryFailure() async throws {
        let fixture = try RemotePolicyFixture(effectiveRevision: 42)
        let store = InMemoryPolicyTrustStore()
        try await PolicyTrustManager(store: store).bootstrap(
            fixture.bootstrap,
            authority: fixture.authority
        )
        let journal = InMemoryPolicyApplicationAcknowledgementJournal()
        let events = RemotePolicyEvents()
        let deliveryLogs = RemotePolicyDeliveryLogs()
        let transport = RemotePolicyTransport(
            effectivePolicy: try JSONEncoder().encode(fixture.envelope),
            acknowledgementResponse: .failure(.transportFailed),
            events: events
        )
        let sessions = RemotePolicySessions()
        let reporter = PolicyApplicationAcknowledgementReporter(
            sessionAcquirer: sessions,
            transport: transport,
            journal: journal,
            acknowledgementID: { "123e4567-e89b-42d3-a456-426614174042" },
            logger: { deliveryLogs.record($0) }
        )
        let refresher = RealWorkerPolicyRefresher(
            client: PolicyRefreshClient(
                sessionAcquirer: sessions,
                transport: transport,
                store: store,
                acknowledgementReporter: reporter
            ),
            authority: fixture.authority
        )
        let directory = try makeRemotePolicyWorkerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = makeRemotePolicyWorker(
            directory: directory,
            refresher: refresher,
            events: events
        )

        #expect(await worker.runCycle() == .immediateRepoll)

        let pending = await journal.pending()
        #expect(pending.map(\.acknowledgement.effectiveRevision) == [42])
        #expect(await transport.acknowledgementRevisions == [42])
        #expect(deliveryLogs.values == [.failed])
        #expect(await events.values == ["effective-policy", "acknowledgement", "offer-poll"])
    }

    private static let validAcknowledgementReceipt = AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: Data(#"{"status":"committed","receivedAt":"2026-08-18T13:20:00Z"}"#.utf8)
    )
}

private struct RealWorkerPolicyRefresher: HomebrewRemotePolicyConvergenceRefreshing {
    let client: PolicyRefreshClient<InMemoryPolicyTrustStore>
    let authority: PolicyBootstrapAuthority

    func refresh() async {
        _ = try? await client.refresh(authority: authority)
    }
}

private actor RemotePolicyTransport:
    PolicyHTTPTransport, PolicyApplicationAcknowledgementTransport
{
    let effectivePolicyBytes: Data
    let acknowledgementResponse: Result<AgentHTTPResponse, AgentHTTPTransportError>
    let events: RemotePolicyEvents
    private(set) var acknowledgementRevisions: [UInt64] = []

    init(
        effectivePolicy: Data,
        acknowledgementResponse: Result<AgentHTTPResponse, AgentHTTPTransportError>,
        events: RemotePolicyEvents
    ) {
        effectivePolicyBytes = effectivePolicy
        self.acknowledgementResponse = acknowledgementResponse
        self.events = events
    }

    func policyTrustBootstrap(
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        throw RemotePolicyFixtureError.unexpectedBootstrap
    }

    func effectivePolicy(
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        await events.append("effective-policy")
        return AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: effectivePolicyBytes)
    }

    func policyApplicationAcknowledgement(
        body: Data,
        deliveryID _: PolicyDeliveryID?,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        let acknowledgement = try PolicyApplicationAcknowledgementProtocolV1.decode(body)
        acknowledgementRevisions.append(acknowledgement.effectiveRevision)
        await events.append("acknowledgement")
        return try acknowledgementResponse.get()
    }
}

private actor RemotePolicySessions: DeviceSessionAcquiring {
    private(set) var count = 0

    func acquireSession() throws -> DeviceSessionCredential {
        count += 1
        return try DeviceSessionCredential(bytes: Data(0 ..< 32))
    }
}

private actor RemotePolicyEvents {
    private(set) var values: [String] = []

    func append(_ value: String) {
        values.append(value)
    }
}

private final class RemotePolicyDeliveryLogs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PolicyApplicationAcknowledgementDeliveryLogEvent] = []

    var values: [PolicyApplicationAcknowledgementDeliveryLogEvent] {
        lock.withLock { stored }
    }

    func record(_ event: PolicyApplicationAcknowledgementDeliveryLogEvent) {
        lock.withLock { stored.append(event) }
    }
}

private struct UnusedRemotePolicyRunner: HomebrewRemoteOperationWorkerRunning {
    func run(
        _: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition {
        throw RemotePolicyFixtureError.unexpectedOperation
    }
}

private func makeRemotePolicyWorker(
    directory: URL,
    refresher: any HomebrewRemotePolicyConvergenceRefreshing,
    events: RemotePolicyEvents
) -> HomebrewRemoteOperationWorker {
    let journal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path)
    let client = HomebrewRemoteOperationClient(
        ports: HomebrewRemoteOperationHTTPPorts(
            receiveOffer: {
                await events.append("offer-poll")
                return nil
            },
            acknowledge: { _ in Data() },
            start: { _ in Data() },
            outputChunk: { _ in Data() },
            result: { _ in Data() }
        ),
        now: { 1 },
        wait: { _ in }
    )
    return HomebrewRemoteOperationWorker(
        client: client,
        committer: HomebrewRemoteOperationJournalCommitter(
            journal: journal,
            client: client,
            now: { 1 }
        ),
        runner: UnusedRemotePolicyRunner(),
        policyConvergenceRefresher: refresher
    )
}

private func makeRemotePolicyWorkerDirectory() throws -> URL {
    let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        .appending(path: "brewmdm-policy-worker-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    guard chown(directory.path, geteuid(), getegid()) == 0,
          chmod(directory.path, S_IRWXU) == 0
    else { throw RemotePolicyFixtureError.unsafeDirectory }
    return directory
}

private struct RemotePolicyFixture {
    let authority: PolicyBootstrapAuthority
    let bootstrap: PolicyTrustBootstrapV2
    let envelope: EffectivePolicyEnvelopeV2

    init(effectiveRevision: UInt64) throws {
        let rootKey = P256.Signing.PrivateKey()
        let instanceID = "123e4567-e89b-42d3-a456-426614174000"
        let deviceID = "123e4567-e89b-42d3-a456-426614174001"
        let rootPublicKey = Self.encode(rootKey.publicKey.x963Representation)
        let rootFingerprint = try EffectivePolicyProtocolV2.keyFingerprint(rootPublicKey)
        let deviceKeyFingerprint = Self.digest(Data("active-device-key".utf8))
        authority = PolicyBootstrapAuthority(
            instanceId: instanceID,
            deviceId: deviceID,
            activeDeviceKeyFingerprint: deviceKeyFingerprint,
            deviceAuthorityVersion: 9,
            canonicalOrigin: "https://control.brewmdm.example",
            expectedPolicyKeyEpoch: 3
        )
        var bootstrap = PolicyTrustBootstrapV2(
            instanceId: instanceID,
            deviceId: deviceID,
            deviceKeyFingerprint: deviceKeyFingerprint,
            deviceAuthorityVersion: 9,
            canonicalOrigin: "https://control.brewmdm.example",
            policyKeyEpoch: 3,
            policyRootPublicKey: rootPublicKey,
            policyRootFingerprint: rootFingerprint,
            signature: Self.placeholderSignature
        )
        bootstrap.signature = try Self.signature(
            rootKey,
            bytes: EffectivePolicyProtocolV2.buildBootstrapBytes(bootstrap)
        )
        self.bootstrap = bootstrap

        let payload = EffectivePolicyPayloadV2(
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
        var envelope = EffectivePolicyEnvelopeV2(
            instanceId: instanceID,
            deviceId: deviceID,
            baselineRevision: effectiveRevision,
            effectiveRevision: effectiveRevision,
            signingKeyEpoch: 3,
            issuedAt: 1_787_059_200,
            payload: payload,
            canonicalPayloadSha256: Self.digest(payloadBytes),
            canonicalPayloadLength: UInt64(payloadBytes.count),
            signatures: [
                EffectivePolicySignatureV2(
                    epoch: 3,
                    signature: Self.placeholderSignature
                )
            ]
        )
        envelope.signatures = [
            EffectivePolicySignatureV2(
                epoch: 3,
                signature: try Self.signature(
                    rootKey,
                    bytes: EffectivePolicyProtocolV2.buildSignedBytes(envelope)
                )
            )
        ]
        self.envelope = envelope
    }

    private static func encode(_ data: Data) -> String {
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(data)
    }

    private static func digest(_ data: Data) -> String {
        encode(Data(SHA256.hash(data: data)))
    }

    private static func signature(
        _ key: P256.Signing.PrivateKey,
        bytes: Data
    ) throws -> String {
        try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            encode(try key.signature(for: bytes).rawRepresentation)
        )
    }

    private static let placeholderSignature =
        "lEOTu7dk0Yvn7z4J_sjOFS3A2IxOoehwCcwOM68mLLl0M7yLYt4w3ZPoTxhSRiJL-cDAHgLA2vnCJMDkCsqopA"
}

private enum RemotePolicyFixtureError: Error {
    case unexpectedBootstrap
    case unexpectedOperation
    case unsafeDirectory
}
