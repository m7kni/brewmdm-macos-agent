import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("remote operation HTTP client")
struct HomebrewRemoteOperationClientTests {
    @Test("a command offer is decoded before the mutation offer path is touched")
    func commandOfferPrecedesMutationOffer() async throws {
        let command = try commandOffer(subcommand: "doctor", mutating: false, target: nil)
        let client = HomebrewRemoteOperationClient(
            ports: ports(
                receiveCommandOffer: { try JSONEncoder().encode(command) },
                receiveOffer: { Issue.record("mutation offer must not be polled"); return nil }
            ),
            now: { 1 }
        )

        #expect(try await client.receiveNextOffer() == .command(command))
    }

    @Test("an acknowledgement receipt must exactly bind the immutable request")
    func acknowledgementCorrelationIsExact() async throws {
        let request = acknowledgementRequest()
        let client = HomebrewRemoteOperationClient(
            ports: ports(acknowledge: { _ in receipt(
                operationID: request.operationId,
                deliveryAttemptID: request.deliveryAttemptId,
                offerDigest: request.offerDigest,
                journalDigest: request.journalDigest
            ) }),
            now: { 1 }
        )

        #expect(try await client.acknowledge(request).journalDigest == request.journalDigest)
    }

    @Test("cross-operation receipts fail closed without reflecting response data")
    func receiptDoesNotEnumerateOtherOperations() async {
        let request = acknowledgementRequest()
        let client = HomebrewRemoteOperationClient(
            ports: ports(acknowledge: { _ in receipt(
                operationID: "99999999-0000-4000-8000-000000000001",
                deliveryAttemptID: request.deliveryAttemptId,
                offerDigest: request.offerDigest,
                journalDigest: request.journalDigest
            ) }),
            now: { 1 }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.invalidReceipt) {
            _ = try await client.acknowledge(request)
        }
    }

    @Test("delivery retry is bounded by the protocol projection")
    func deliveryRetryIsBounded() async {
        let attempts = Counter()
        let sleeps = Counter()
        let client = HomebrewRemoteOperationClient(
            ports: ports(acknowledge: { _ in
                await attempts.increment()
                throw ClientTestError.unavailable
            }),
            now: { 1 },
            wait: { _ in await sleeps.increment() }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.deliveryFailed) {
            _ = try await client.acknowledge(acknowledgementRequest())
        }
        #expect(await attempts.value == Int(OperationTransportLimitsV1.maximumDeliveryAttempts))
        #expect(await sleeps.value == Int(OperationTransportLimitsV1.maximumDeliveryAttempts - 1))
    }

    @Test("delivery retry uses the limits-derived exponential delay sequence with bounded jitter", arguments: [0.0, 0.5, 1.0])
    func deliveryRetryUsesLimitsDerivedDelays(draw: Double) async {
        let delays = Delays()
        let client = HomebrewRemoteOperationClient(
            ports: ports(acknowledge: { _ in throw ClientTestError.unavailable }),
            now: { 1 },
            random: { draw },
            wait: { delay in await delays.append(delay) }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.deliveryFailed) {
            _ = try await client.acknowledge(acknowledgementRequest())
        }
        let expected = expectedRetryDelays().map { base in
            min(Double(OperationTransportLimitsV1.retryMaximumSeconds), Double(base) * (1 + draw / 4))
        }
        #expect(await delays.values == expected)
    }

    @Test("a retry replays exactly the same acknowledgement bytes")
    func retryDoesNotMutateIdempotentRequest() async throws {
        let request = acknowledgementRequest()
        let bodies = Bodies()
        let calls = Counter()
        let client = HomebrewRemoteOperationClient(
            ports: ports(acknowledge: { body in
                await bodies.append(body)
                await calls.increment()
                if await calls.value == 1 { throw ClientTestError.unavailable }
                return receipt(
                    operationID: request.operationId,
                    deliveryAttemptID: request.deliveryAttemptId,
                    offerDigest: request.offerDigest,
                    journalDigest: request.journalDigest
                )
            }),
            now: { 1 },
            wait: { _ in }
        )

        _ = try await client.acknowledge(request)
        #expect(await bodies.values.count == 2)
        #expect(await bodies.values[0] == bodies.values[1])
    }

    @Test("cancellation before dispatch does not leave a network operation behind")
    func cancellationPreventsDispatch() async {
        let calls = Counter()
        let client = HomebrewRemoteOperationClient(
            ports: ports(acknowledge: { _ in
                await calls.increment()
                return Data()
            }),
            now: { 1 }
        )
        let task = Task { try await client.acknowledge(acknowledgementRequest()) }
        task.cancel()

        await #expect(throws: HomebrewRemoteOperationClientError.cancelled) {
            _ = try await task.value
        }
        #expect(await calls.value == 0)
    }

    @Test("the production retry backoff exits on cancellation before a second dispatch")
    func cancellationDuringProductionBackoffPreventsRetry() async {
        let attempts = Counter()
        let client = HomebrewRemoteOperationClient(
            ports: ports(acknowledge: { _ in
                await attempts.increment()
                throw ClientTestError.unavailable
            }),
            now: { 1 }
        )
        let task = Task { try await client.acknowledge(acknowledgementRequest()) }

        while await attempts.value == 0 { await Task.yield() }
        await Task.yield()
        task.cancel()

        await #expect(throws: HomebrewRemoteOperationClientError.cancelled) {
            _ = try await task.value
        }
        #expect(await attempts.value == 1)
    }

    @Test("malformed outbound acknowledgements are refused before invoking their port")
    func malformedAcknowledgementDoesNotReachPort() async {
        let calls = Counter()
        let invalid = OperationAcknowledgementRequestV1(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: "not-a-digest", journalDigest: digest(0x22), acknowledgedAt: 9
        )
        let client = HomebrewRemoteOperationClient(
            ports: ports(acknowledge: { _ in await calls.increment(); return Data() }), now: { 1 }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.deliveryFailed) {
            _ = try await client.acknowledge(invalid)
        }
        #expect(await calls.value == 0)
    }

    @Test("malformed outbound starts are refused before invoking their port")
    func malformedStartDoesNotReachPort() async {
        let calls = Counter()
        let invalid = OperationStartRequestV1(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11), journalDigest: digest(0x22),
            policyIdentity: policyIdentity(), preStateDigest: "not-a-digest", requestedAt: 9
        )
        let client = HomebrewRemoteOperationClient(
            ports: ports(start: { _ in await calls.increment(); return Data() }), now: { 1 }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.deliveryFailed) {
            _ = try await client.start(invalid)
        }
        #expect(await calls.value == 0)
    }

    @Test("malformed outbound output is refused before invoking its port")
    func malformedOutputDoesNotReachPort() async {
        let calls = Counter()
        let invalid = OperationOutputChunkV1(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11), ordinal: 0, payloadDigest: digest(0x22), payload: ""
        )
        let client = HomebrewRemoteOperationClient(
            ports: ports(outputChunk: { _ in await calls.increment(); return Data() }), now: { 1 }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.deliveryFailed) {
            _ = try await client.sendOutputChunk(invalid)
        }
        #expect(await calls.value == 0)
    }

    @Test("malformed outbound results are refused before invoking their port")
    func malformedResultDoesNotReachPort() async {
        let calls = Counter()
        let invalid = OperationResultV1(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11), journalDigest: digest(0x22), postStateDigest: nil,
            containmentReportDigest: digest(0x33),
            outputManifest: .init(
                disposition: "not-captured", chunkDigests: [], aggregateDigest: digest(0x44),
                redactedBytes: 0, truncated: false
            ), completedAt: 9
        )
        let client = HomebrewRemoteOperationClient(
            ports: ports(result: { _ in await calls.increment(); return Data() }), now: { 1 }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.deliveryFailed) {
            _ = try await client.sendResult(invalid)
        }
        #expect(await calls.value == 0)
    }

    @Test("command result delivery encodes the dedicated receipt family")
    func commandResultUsesDedicatedReceipt() async throws {
        let result = commandResult()
        let client = HomebrewRemoteOperationClient(
            ports: ports(commandResult: { body in
                #expect(try decodeCommandResultV1(body) == result)
                return try commandResultReceipt(
                    operationID: result.operationId,
                    deliveryAttemptID: result.deliveryAttemptId,
                    offerDigest: result.offerDigest,
                    outputManifestDigest: digestText(result.outputManifest)
                )
            }),
            now: { 1 }
        )

        #expect(try await client.sendCommandResult(result).targetState == "succeeded")
    }

    @Test("an expired otherwise-valid offer is refused without exposing a transport response")
    func expiredOfferFailsClosed() async throws {
        let offer = try operationOffer(offeredAt: 1, leaseExpiresAt: 2)
        let client = HomebrewRemoteOperationClient(
            ports: ports(receiveOffer: { try JSONEncoder().encode(offer) }), now: { 2 }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.invalidOffer) {
            _ = try await client.receiveOffer()
        }
    }

    @Test("start, output, and result receipts each bind their request correlation fields")
    func remainingReceiptCorrelationIsExact() async throws {
        let start = startRequest()
        let chunk = outputChunk()
        let result = result()
        let manifestDigest = try digestText(result.outputManifest)
        let startClient = HomebrewRemoteOperationClient(
            ports: ports(start: { _ in startReceipt(
                operationID: start.operationId, deliveryAttemptID: "29999999-0000-4000-8000-000000000001",
                offerDigest: start.offerDigest, policyIdentity: start.policyIdentity
            ) }), now: { 1 }
        )
        let chunkClient = HomebrewRemoteOperationClient(
            ports: ports(outputChunk: { _ in outputChunkReceipt(
                operationID: chunk.operationId, deliveryAttemptID: chunk.deliveryAttemptId,
                offerDigest: chunk.offerDigest, ordinal: chunk.ordinal, payloadDigest: digest(0x66)
            ) }), now: { 1 }
        )
        let resultClient = HomebrewRemoteOperationClient(
            ports: ports(result: { _ in resultReceipt(
                operationID: result.operationId, deliveryAttemptID: result.deliveryAttemptId,
                offerDigest: result.offerDigest, containmentReportDigest: digest(0x77),
                outputManifestDigest: manifestDigest
            ) }), now: { 1 }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.invalidReceipt) {
            _ = try await startClient.start(start)
        }
        await #expect(throws: HomebrewRemoteOperationClientError.invalidReceipt) {
            _ = try await chunkClient.sendOutputChunk(chunk)
        }
        await #expect(throws: HomebrewRemoteOperationClientError.invalidReceipt) {
            _ = try await resultClient.sendResult(result)
        }
    }

    @Test("failure delivery replays exact durable request bytes and binds its receipt")
    func failureDeliveryReplaysExactBytes() async throws {
        let request = failureRequestBytes()
        let seen = Bodies()
        let client = HomebrewRemoteOperationClient(
            ports: ports(failure: { body in
                await seen.append(body)
                let request = try decodeOperationFailureRequestV1(body)
                return self.failureReceipt(for: request)
            }),
            now: { 1 }
        )

        _ = try await client.sendFailure(requestBytes: request)
        #expect(await seen.values == [request])
    }

    @Test("a mismatched failure receipt fails closed")
    func failureReceiptMismatchFailsClosed() async {
        let request = failureRequestBytes()
        let client = HomebrewRemoteOperationClient(
            ports: ports(failure: { _ in
                let value = try decodeOperationFailureRequestV1(request)
                return Data(#"{"schemaId":"urn:brewmdm:protocol:operation-failure-receipt:v1","protocolVersion":1,"operationId":"\#(value.operationId)","deliveryAttemptId":"\#(value.deliveryAttemptId)","offerDigest":"\#(value.offerDigest)","journalDigest":"\#(self.digest(0x33))","stage":"\#(value.stage)","failureReason":"\#(value.failureReason)","targetState":"failed","acceptedAt":10}"#.utf8)
            }),
            now: { 1 }
        )

        await #expect(throws: HomebrewRemoteOperationClientError.invalidReceipt) {
            _ = try await client.sendFailure(requestBytes: request)
        }
    }

    private func acknowledgementRequest() -> OperationAcknowledgementRequestV1 {
        OperationAcknowledgementRequestV1(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11),
            journalDigest: digest(0x22),
            acknowledgedAt: 9
        )
    }

    private func ports(
        receiveCommandOffer: @escaping @Sendable () async throws -> Data? = { nil },
        receiveOffer: @escaping @Sendable () async throws -> Data? = { nil },
        acknowledge: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        start: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        outputChunk: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        commandOutputChunk: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        result: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        commandResult: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        failure: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        commandFailure: @escaping @Sendable (Data) async throws -> Data = { _ in Data() }
    ) -> HomebrewRemoteOperationHTTPPorts {
        HomebrewRemoteOperationHTTPPorts(
            receiveCommandOffer: receiveCommandOffer, receiveOffer: receiveOffer, acknowledge: acknowledge, start: start,
            outputChunk: outputChunk, commandOutputChunk: commandOutputChunk,
            result: result, commandResult: commandResult,
            failure: failure, commandFailure: commandFailure
        )
    }

    private func failureRequestBytes() -> Data {
        Data(#"{"schemaId":"urn:brewmdm:protocol:operation-failure-request:v1","protocolVersion":1,"operationId":"10000000-0000-4000-8000-000000000001","deliveryAttemptId":"20000000-0000-4000-8000-000000000001","offerDigest":"\#(digest(0x11))","journalDigest":"\#(digest(0x22))","stage":"prelaunch","failureReason":"policy-changed","failedAt":9}"#.utf8)
    }

    private func failureReceipt(for request: OperationFailureRequestV1) -> Data {
        Data(#"{"schemaId":"urn:brewmdm:protocol:operation-failure-receipt:v1","protocolVersion":1,"operationId":"\#(request.operationId)","deliveryAttemptId":"\#(request.deliveryAttemptId)","offerDigest":"\#(request.offerDigest)","journalDigest":"\#(request.journalDigest)","stage":"\#(request.stage)","failureReason":"\#(request.failureReason)","targetState":"failed","acceptedAt":10}"#.utf8)
    }

    private func receipt(
        operationID: String, deliveryAttemptID: String, offerDigest: String, journalDigest: String
    ) -> Data {
        Data(#"{"schemaId":"urn:brewmdm:protocol:operation-acknowledgement-receipt:v1","protocolVersion":1,"operationId":"\#(operationID)","deliveryAttemptId":"\#(deliveryAttemptID)","offerDigest":"\#(offerDigest)","journalDigest":"\#(journalDigest)","state":"acknowledged","acceptedAt":10}"#.utf8)
    }
    private func digest(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }

    private func policyIdentity() -> PolicyIdentityV1 {
        .init(effectiveRevision: 1, authenticatedEnvelopeDigest: digest(0x55))
    }

    private func startRequest() -> OperationStartRequestV1 {
        .init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11), journalDigest: digest(0x22), policyIdentity: policyIdentity(),
            preStateDigest: digest(0x33), requestedAt: 9
        )
    }

    private func outputChunk() -> OperationOutputChunkV1 {
        let payload = try! buildOperationOutputSummaryBytesV1(
            OperationOutputSummaryV1(
                stdoutCategories: [], stderrCategories: [], termination: "succeeded"
            )
        )
        return .init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11), ordinal: 0,
            payloadDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: payload))
            ),
            payload: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(payload)
        )
    }

    private func result() -> OperationResultV1 {
        .init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11), journalDigest: digest(0x22), postStateDigest: nil,
            containmentReportDigest: digest(0x33), outputManifest: .init(
                disposition: "not-captured", chunkDigests: [],
                aggregateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    Data(SHA256.hash(data: Data()))
                ), redactedBytes: 0, truncated: false
            ), completedAt: 9
        )
    }

    private func commandResult() -> CommandResultV1 {
        .init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11), journalDigest: digest(0x22), exitStatus: 2,
            outputManifest: .init(
                disposition: "not-captured", chunkDigests: [],
                aggregateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    Data(SHA256.hash(data: Data()))
                ), redactedBytes: 0, truncated: false
            ), completedAt: 9
        )
    }

    private func operationOffer(offeredAt: UInt64, leaseExpiresAt: UInt64) throws -> OperationOfferV1 {
        try buildOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001", requestDigest: digest(0x11),
            targetBinding: .init(
                endpointId: "30000000-0000-4000-8000-000000000001",
                deviceKeyId: "40000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: digest(0x22), authorityVersion: 1
            ), operation: .install, target: .init(kind: .formula, identity: "homebrew/core/wget"),
            policyIdentity: policyIdentity(), offeredAt: offeredAt, leaseExpiresAt: leaseExpiresAt
        ))
    }

    private func startReceipt(
        operationID: String, deliveryAttemptID: String, offerDigest: String, policyIdentity: PolicyIdentityV1
    ) -> Data {
        Data(#"{"schemaId":"urn:brewmdm:protocol:operation-start-receipt:v1","protocolVersion":1,"operationId":"\#(operationID)","deliveryAttemptId":"\#(deliveryAttemptID)","offerDigest":"\#(offerDigest)","state":"running","policyIdentity":{"effectiveRevision":\#(policyIdentity.effectiveRevision),"authenticatedEnvelopeDigest":"\#(policyIdentity.authenticatedEnvelopeDigest)"},"acceptedAt":10}"#.utf8)
    }

    private func outputChunkReceipt(
        operationID: String, deliveryAttemptID: String, offerDigest: String, ordinal: UInt64, payloadDigest: String
    ) -> Data {
        Data(#"{"schemaId":"urn:brewmdm:protocol:operation-output-chunk-receipt:v1","protocolVersion":1,"operationId":"\#(operationID)","deliveryAttemptId":"\#(deliveryAttemptID)","offerDigest":"\#(offerDigest)","ordinal":\#(ordinal),"payloadDigest":"\#(payloadDigest)","acceptedAt":10}"#.utf8)
    }

    private func resultReceipt(
        operationID: String, deliveryAttemptID: String, offerDigest: String, containmentReportDigest: String,
        outputManifestDigest: String
    ) -> Data {
        Data(#"{"schemaId":"urn:brewmdm:protocol:operation-result-receipt:v1","protocolVersion":1,"operationId":"\#(operationID)","deliveryAttemptId":"\#(deliveryAttemptID)","offerDigest":"\#(offerDigest)","containmentReportDigest":"\#(containmentReportDigest)","outputManifestDigest":"\#(outputManifestDigest)","targetState":"succeeded","acceptedAt":10}"#.utf8)
    }

    private func commandResultReceipt(
        operationID: String, deliveryAttemptID: String, offerDigest: String,
        outputManifestDigest: String
    ) -> Data {
        Data(#"{"schemaId":"urn:brewmdm:protocol:command-result-receipt:v1","protocolVersion":1,"operationId":"\#(operationID)","deliveryAttemptId":"\#(deliveryAttemptID)","offerDigest":"\#(offerDigest)","outputManifestDigest":"\#(outputManifestDigest)","targetState":"succeeded","acceptedAt":10}"#.utf8)
    }

    private func digestText(_ manifest: OperationOutputManifestV1) throws -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashOperationV1(.outputManifest(manifest))
        )
    }

    private func expectedRetryDelays() -> [UInt64] {
        (0 ..< Int(OperationTransportLimitsV1.maximumDeliveryAttempts - 1)).map { attempt in
            let proposed = OperationTransportLimitsV1.retryBaseSeconds.multipliedReportingOverflow(
                by: UInt64(1) << UInt64(attempt)
            )
            return min(
                OperationTransportLimitsV1.retryMaximumSeconds,
                proposed.overflow ? OperationTransportLimitsV1.retryMaximumSeconds : proposed.partialValue
            )
        }
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private actor Bodies {
    private(set) var values: [Data] = []
    func append(_ value: Data) { values.append(value) }
}

private actor Delays {
    private(set) var values: [TimeInterval] = []
    func append(_ value: TimeInterval) { values.append(value) }
}

private enum ClientTestError: Error { case unavailable }
