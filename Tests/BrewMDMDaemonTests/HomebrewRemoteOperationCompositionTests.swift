import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMProtocol
import BrewMDMReportingTransport
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMDaemon

struct HomebrewRemoteOperationCompositionTests {
    @Test("WebSocket success does not invoke long-poll")
    func webSocketOfferIsPrimary() async throws {
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 7, count: 32))
        let probe = OfferReceptionProbe(webSocketResult: .success(Data("offer".utf8)))
        let receiver = HomebrewOperationOfferReceiver(
            webSocketOffer: { try await probe.webSocket($0) },
            longPollOffer: { try await probe.longPoll($0) }
        )

        let reception = try await receiver.receive(credential: credential)

        #expect(reception == HomebrewOperationOfferReception(
            bytes: Data("offer".utf8), transport: .webSocket
        ))
        #expect(await probe.webSocketCredential === credential)
        #expect(await probe.longPollCredential == nil)
    }

    @Test("connection failure falls back once with the same credential object")
    func unavailableWebSocketFallsBackWithSameCredential() async throws {
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 8, count: 32))
        let probe = OfferReceptionProbe(
            webSocketResult: .failure(AgentHTTPTransportError.transportFailed),
            longPollResult: .success(Data("fallback".utf8))
        )
        let receiver = HomebrewOperationOfferReceiver(
            webSocketOffer: { try await probe.webSocket($0) },
            longPollOffer: { try await probe.longPoll($0) }
        )

        let reception = try await receiver.receive(credential: credential)

        #expect(reception == HomebrewOperationOfferReception(
            bytes: Data("fallback".utf8), transport: .longPoll
        ))
        #expect(await probe.webSocketCredential === credential)
        #expect(await probe.longPollCredential === credential)
    }

    @Test(
        "invalid frames, authorization responses, bounds failures, and cancellation do not fall back",
        arguments: [
            AgentHTTPTransportError.invalidResponse,
            AgentHTTPTransportError.responseTooLarge,
            AgentHTTPTransportError.cancelled,
        ]
    )
    func failClosedWebSocketErrorsDoNotFallBack(
        error: AgentHTTPTransportError
    ) async throws {
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 9, count: 32))
        let probe = OfferReceptionProbe(webSocketResult: .failure(error))
        let receiver = HomebrewOperationOfferReceiver(
            webSocketOffer: { try await probe.webSocket($0) },
            longPollOffer: { try await probe.longPoll($0) }
        )

        await #expect(throws: error) {
            _ = try await receiver.receive(credential: credential)
        }
        #expect(await probe.longPollCredential == nil)
    }

    @Test("a succeeded result receipt queues exactly one inventory publication")
    func succeededReceiptQueuesOnePublication() async throws {
        let probe = PublicationProbe()
        let publisher = publisher(probe: probe)
        let trigger = HomebrewInventoryPublicationTrigger(publisher: publisher)
        let result = try resultBytes()

        await trigger.resultAccepted(request: result, receipt: try resultReceipt(for: result))

        #expect(await eventually { await probe.reportCount == 1 })
    }

    @Test("failed, malformed, and mismatched result receipts do not publish inventory")
    func nonSucceededOrUnassociatedReceiptsDoNotPublish() async throws {
        let probe = PublicationProbe()
        let publisher = publisher(probe: probe)
        let trigger = HomebrewInventoryPublicationTrigger(publisher: publisher)
        let result = try resultBytes()

        await trigger.resultAccepted(
            request: result,
            receipt: try resultReceipt(for: result, targetState: "failed")
        )
        await trigger.resultAccepted(request: Data("{}".utf8), receipt: Data("{}".utf8))
        await trigger.resultAccepted(
            request: result,
            receipt: try resultReceipt(
                for: result,
                operationID: "99999999-0000-4000-8000-000000000001"
            )
        )
        for _ in 0 ..< 20 { await Task.yield() }

        #expect(await probe.reportCount == 0)
    }

    @Test("multiple successful receipts serialize their inventory publications")
    func successfulReceiptsSerialize() async throws {
        let probe = PublicationProbe(delay: .milliseconds(10))
        let publisher = publisher(probe: probe)
        let trigger = HomebrewInventoryPublicationTrigger(publisher: publisher)
        let result = try resultBytes()
        let receipt = try resultReceipt(for: result)

        for _ in 0 ..< 3 {
            await trigger.resultAccepted(request: result, receipt: receipt)
        }

        #expect(await eventually { await probe.reportCount == 3 })
        #expect(await probe.maximumConcurrentReports == 1)
    }

    @Test("publication failure records its bounded cause and does not stop later queued work")
    func publicationFailureIsBoundedAndQueueContinues() async {
        let probe = PublicationProbe(failures: [true, false])
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let logger = EndpointLogRecorder()
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { try await probe.report() },
            statusStore: statusStore,
            logger: logger,
            now: { 123 }
        )

        await publisher.publish()
        await publisher.publish()

        #expect(await eventually { await probe.reportCount == 2 })
        let snapshot = statusStore.daemonStatus()
        #expect(snapshot.state.rawValue == "enrolled-not-converging")
        #expect(snapshot.blockingReason?.rawValue == "inventory-publication-unavailable")
        #expect(snapshot.lastCheckInAt == 123)
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryPublicationFailed,
            cause: .inventoryUnavailable
        )))
        #expect(logger.records.last == BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryPublished
        ))
    }

    @Test("the inventory collection boundary records the collector's bounded cause")
    func inventoryCollectionBoundaryPreservesCollectorCause() async {
        let logger = EndpointLogRecorder()
        let boundary = HomebrewInventoryCollectionLoggingBoundary(logger: logger)
        let collector = HomebrewInventoryCollector(
            runner: FailingInventoryCommandRunner(),
            clock: FixedInventoryClock()
        )

        await #expect(throws: HomebrewInventoryCollectorError.inventoryCommandFailed) {
            _ = try await boundary.collect {
                try await collector.collect(agentVersion: "test", catalogueFormulaIdentities: [])
            }
        }
        #expect(logger.records == [BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryCollectionFailed,
            cause: .inventoryCommandFailed
        )])
    }

    @Test(
        "failure terminal logging preserves prelaunch and post-start dispositions",
        arguments: [
            ("prelaunch", BrewMDMEndpointLogDisposition.prelaunchFailed),
            ("post-start", BrewMDMEndpointLogDisposition.postStartFailed),
        ]
    )
    func failureTerminalDisposition(
        stage: String,
        expected: BrewMDMEndpointLogDisposition
    ) throws {
        #expect(
            HomebrewRemoteOperationTerminalLogDisposition.failure(
                request: try failureRequest(stage: stage),
                receipt: try failureReceipt(stage: stage)
            ) == expected
        )
    }

    @Test("startup and terminal successes share the same inventory publisher")
    func startupAndTerminalSuccessSharePublisher() async throws {
        let probe = PublicationProbe()
        let publisher = publisher(probe: probe)
        let trigger = HomebrewInventoryPublicationTrigger(publisher: publisher)
        let result = try resultBytes()

        await publisher.publish()
        await trigger.resultAccepted(request: result, receipt: try resultReceipt(for: result))

        #expect(await eventually { await probe.reportCount == 2 })
    }

    @Test("target authority rereads the binding and signing key")
    func targetAuthorityRereadsSources() async throws {
        let key = CompositionSigningKey()
        let fingerprint = Data(SHA256.hash(data: try await key.publicKeyX963()))
        let first = try binding(
            deviceID: "10000000-0000-4000-8000-000000000001",
            fingerprint: fingerprint
        )
        let second = try binding(
            deviceID: "10000000-0000-4000-8000-000000000002",
            fingerprint: fingerprint
        )
        let bindingStore = CompositionBindingStore([first, second])
        let keyProvider = CompositionKeyProvider([key, key])
        let provider = HomebrewRemoteTargetBindingProvider(
            bindingStore: bindingStore,
            keyProvider: keyProvider
        )

        let firstAuthority = try await provider.currentTargetBinding()
        let secondAuthority = try await provider.currentTargetBinding()

        #expect(firstAuthority.endpointID == first.deviceID)
        #expect(secondAuthority.endpointID == second.deviceID)
        #expect(bindingStore.readCount == 2)
        #expect(await keyProvider.loadCount == 2)
    }

    @Test("target authority fails closed when the live signing key changes")
    func targetAuthorityRejectsChangedKey() async throws {
        let enrolledKey = CompositionSigningKey()
        let replacementKey = CompositionSigningKey()
        let enrolledFingerprint = Data(
            SHA256.hash(data: try await enrolledKey.publicKeyX963())
        )
        let provider = HomebrewRemoteTargetBindingProvider(
            bindingStore: CompositionBindingStore([
                try binding(
                    deviceID: "10000000-0000-4000-8000-000000000001",
                    fingerprint: enrolledFingerprint
                ),
            ]),
            keyProvider: CompositionKeyProvider([replacementKey])
        )

        await #expect(throws: HomebrewRemoteOperationCompositionError.unavailable) {
            try await provider.currentTargetBinding()
        }
    }

    private func binding(
        deviceID: String,
        fingerprint: Data
    ) throws -> BrewMDMEnrollmentBinding {
        try BrewMDMEnrollmentBinding(
            origin: "https://control.example.test",
            instanceID: "20000000-0000-4000-8000-000000000001",
            deviceID: deviceID,
            keyID: "30000000-0000-4000-8000-000000000001",
            keyFingerprint: fingerprint,
            deviceAuthorityVersion: 1,
            expectedPolicyKeyEpoch: 1
        )
    }

    private func publisher(
        probe: PublicationProbe
    ) -> HomebrewInventoryPublicationPublisher {
        HomebrewInventoryPublicationPublisher(
            report: { try await probe.report() },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )
    }

    private func resultBytes() throws -> Data {
        try JSONEncoder().encode(result())
    }

    private func result() -> OperationResultV1 {
        OperationResultV1(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11),
            journalDigest: digest(0x22),
            postStateDigest: digest(0x33),
            containmentReportDigest: digest(0x44),
            outputManifest: .init(
                disposition: "not-captured",
                chunkDigests: [],
                aggregateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    Data(SHA256.hash(data: Data()))
                ),
                redactedBytes: 0,
                truncated: false
            ),
            completedAt: 9
        )
    }

    private func resultReceipt(
        for bytes: Data,
        targetState: String = "succeeded",
        operationID: String? = nil
    ) throws -> Data {
        let request = try decodeOperationResultV1(bytes)
        let manifestDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashOperationV1(.outputManifest(request.outputManifest))
        )
        return Data(
            #"{"schemaId":"urn:brewmdm:protocol:operation-result-receipt:v1","protocolVersion":1,"operationId":"\#(operationID ?? request.operationId)","deliveryAttemptId":"\#(request.deliveryAttemptId)","offerDigest":"\#(request.offerDigest)","containmentReportDigest":"\#(request.containmentReportDigest)","outputManifestDigest":"\#(manifestDigest)","targetState":"\#(targetState)","acceptedAt":10}"#
                .utf8
        )
    }

    private func digest(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }

    private func failureRequest(stage: String) throws -> Data {
        let reason = stage == "prelaunch"
            ? "policy-changed"
            : "report-construction-or-reservation-unavailable"
        return Data(
            #"{"schemaId":"urn:brewmdm:protocol:operation-failure-request:v1","protocolVersion":1,"operationId":"10000000-0000-4000-8000-000000000001","deliveryAttemptId":"20000000-0000-4000-8000-000000000001","offerDigest":"\#(digest(0x11))","journalDigest":"\#(digest(0x22))","stage":"\#(stage)","failureReason":"\#(reason)","failedAt":9}"#.utf8
        )
    }

    private func failureReceipt(stage: String) throws -> Data {
        let reason = stage == "prelaunch"
            ? "policy-changed"
            : "report-construction-or-reservation-unavailable"
        return Data(
            #"{"schemaId":"urn:brewmdm:protocol:operation-failure-receipt:v1","protocolVersion":1,"operationId":"10000000-0000-4000-8000-000000000001","deliveryAttemptId":"20000000-0000-4000-8000-000000000001","offerDigest":"\#(digest(0x11))","journalDigest":"\#(digest(0x22))","stage":"\#(stage)","failureReason":"\#(reason)","targetState":"failed","acceptedAt":10}"#.utf8
        )
    }

    private func eventually(
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0 ..< 1_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }
}

private actor OfferReceptionProbe {
    private let webSocketResult: Result<Data, AgentHTTPTransportError>
    private let longPollResult: Result<Data?, AgentHTTPTransportError>
    private(set) var webSocketCredential: DeviceSessionCredential?
    private(set) var longPollCredential: DeviceSessionCredential?

    init(
        webSocketResult: Result<Data, AgentHTTPTransportError>,
        longPollResult: Result<Data?, AgentHTTPTransportError> = .success(nil)
    ) {
        self.webSocketResult = webSocketResult
        self.longPollResult = longPollResult
    }

    func webSocket(_ credential: DeviceSessionCredential) throws -> Data {
        webSocketCredential = credential
        return try webSocketResult.get()
    }

    func longPoll(_ credential: DeviceSessionCredential) throws -> Data? {
        longPollCredential = credential
        return try longPollResult.get()
    }
}

private actor PublicationProbe {
    private var failures: [Bool]
    private let delay: Duration
    private(set) var reportCount = 0
    private var activeReports = 0
    private(set) var maximumConcurrentReports = 0

    init(failures: [Bool] = [], delay: Duration = .zero) {
        self.failures = failures
        self.delay = delay
    }

    func report() async throws {
        let shouldFail = failures.isEmpty ? false : failures.removeFirst()
        reportCount += 1
        activeReports += 1
        maximumConcurrentReports = max(maximumConcurrentReports, activeReports)
        if delay != .zero {
            try await Task.sleep(for: delay)
        }
        activeReports -= 1
        if shouldFail { throw PublicationProbeError.unavailable }
    }
}

private enum PublicationProbeError: Error { case unavailable }

private struct FailingInventoryCommandRunner: HomebrewCommandRunning {
    func run(_: HomebrewCommand) async throws -> HomebrewCommandOutput {
        throw PublicationProbeError.unavailable
    }
}

private struct FixedInventoryClock: HomebrewInventoryClock {
    func now() async -> Date { Date(timeIntervalSince1970: 0) }
}

private final class CompositionBindingStore:
    BrewMDMEnrollmentBindingStoring, @unchecked Sendable
{
    private let lock = NSLock()
    private var bindings: [BrewMDMEnrollmentBinding]
    private var reads = 0

    init(_ bindings: [BrewMDMEnrollmentBinding]) {
        self.bindings = bindings
    }

    var readCount: Int { lock.withLock { reads } }

    func read() throws -> BrewMDMEnrollmentBinding {
        try lock.withLock {
            guard !bindings.isEmpty else { throw BrewMDMEnrollmentBindingError.absent }
            reads += 1
            return bindings.removeFirst()
        }
    }

    func persist(_: BrewMDMEnrollmentBinding) throws {
        throw BrewMDMEnrollmentBindingError.persistence
    }
}

private actor CompositionKeyProvider: DeviceIdentityKeyProvider {
    private var keys: [any DeviceIdentitySigningKey]
    private(set) var loadCount = 0

    init(_ keys: [any DeviceIdentitySigningKey]) {
        self.keys = keys
    }

    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey {
        guard !keys.isEmpty else { throw DeviceIdentityError.keyCreationFailed }
        loadCount += 1
        return keys.removeFirst()
    }
}

private final class CompositionSigningKey:
    DeviceIdentitySigningKey, @unchecked Sendable
{
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }

    func sign(
        _ message: Data,
        purpose _: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}
