import BrewMDMProtocol
import CryptoKit
import Foundation

@testable import BrewMDMMacOSProcess

actor UpgradeSafetyOperationServerFixture {
    private var offers: [OperationOfferV1]
    private let now: @Sendable () -> UInt64
    private var acceptedStarts: [String: (request: Data, receipt: Data)] = [:]
    private var leaseEnds: [String: UInt64] = [:]
    private var reports: [String: HomebrewContainmentReportV1] = [:]
    private var startResponseLost = false
    private(set) var startAttempts: [Data] = []
    private(set) var pollCount = 0
    private(set) var failureCount = 0
    var startCount: Int { startAttempts.count }

    init(initialOffers: [OperationOfferV1], now: @escaping @Sendable () -> UInt64) {
        offers = initialOffers
        self.now = now
    }

    func setStartResponseLost(_ lost: Bool) {
        startResponseLost = lost
    }

    func enqueueOffer(_ offer: OperationOfferV1) {
        offers.append(offer)
    }

    func recordReport(_ report: HomebrewContainmentReportV1) {
        reports[report.executionId] = report
    }

    nonisolated func ports() -> HomebrewRemoteOperationHTTPPorts {
        HomebrewRemoteOperationHTTPPorts(
            receiveOffer: { try await self.nextOfferBytes() },
            acknowledge: { try await self.acknowledge($0) },
            start: { try await self.start($0) },
            outputChunk: { _ in Data() },
            result: { try await self.result($0) },
            failure: { try await self.failure($0) }
        )
    }

    private func nextOfferBytes() throws -> Data? {
        pollCount += 1
        guard !offers.isEmpty else { return nil }
        let offer = offers.removeFirst()
        leaseEnds[offer.deliveryAttemptId] = offer.leaseExpiresAt
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(offer)
    }

    private func acknowledge(_ body: Data) throws -> Data {
        let request = try decodeOperationAcknowledgementRequestV1(body)
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_acknowledgement_receipt,
            "protocolVersion": 1,
            "operationId": request.operationId,
            "deliveryAttemptId": request.deliveryAttemptId,
            "offerDigest": request.offerDigest,
            "journalDigest": request.journalDigest,
            "state": "acknowledged",
            "acceptedAt": now(),
        ], options: [.sortedKeys])
    }

    private func start(_ body: Data) throws -> Data {
        startAttempts.append(body)
        let request = try decodeOperationStartRequestV1(body)
        if let accepted = acceptedStarts[request.deliveryAttemptId] {
            guard accepted.request == body, !startResponseLost else {
                throw HomebrewRemoteOperationClientError.deliveryFailed
            }
            return accepted.receipt
        }
        guard let leaseEnd = leaseEnds[request.deliveryAttemptId], now() < leaseEnd else {
            throw HomebrewRemoteOperationClientError.deliveryFailed
        }
        let receipt = try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_start_receipt,
            "protocolVersion": 1,
            "operationId": request.operationId,
            "deliveryAttemptId": request.deliveryAttemptId,
            "offerDigest": request.offerDigest,
            "state": "running",
            "policyIdentity": [
                "effectiveRevision": request.policyIdentity.effectiveRevision,
                "authenticatedEnvelopeDigest": request.policyIdentity.authenticatedEnvelopeDigest,
            ],
            "acceptedAt": now(),
        ], options: [.sortedKeys])
        acceptedStarts[request.deliveryAttemptId] = (body, receipt)
        if startResponseLost { throw HomebrewRemoteOperationClientError.deliveryFailed }
        return receipt
    }

    private func result(_ body: Data) throws -> Data {
        let request = try decodeOperationResultV1(body)
        guard let report = reports[request.operationId],
              request.containmentReportDigest == (try encodeHomebrewContainmentReportDigestV1(
                  canonicalHomebrewContainmentReportDigest(report)
              )), request.postStateDigest == report.postStateDigest
        else { throw HomebrewRemoteOperationClientError.deliveryFailed }
        let succeeded = report.outcome == .executedContained || report.outcome == .executedWithAdmittedDivergence
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_result_receipt,
            "protocolVersion": 1,
            "operationId": request.operationId,
            "deliveryAttemptId": request.deliveryAttemptId,
            "offerDigest": request.offerDigest,
            "containmentReportDigest": request.containmentReportDigest,
            "outputManifestDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                try hashOperationV1(.outputManifest(request.outputManifest))
            ),
            "targetState": succeeded ? "succeeded" : "failed",
            "acceptedAt": now(),
        ], options: [.sortedKeys])
    }

    private func failure(_ body: Data) throws -> Data {
        failureCount += 1
        let request = try decodeOperationFailureRequestV1(body)
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_failure_receipt,
            "protocolVersion": 1,
            "operationId": request.operationId,
            "deliveryAttemptId": request.deliveryAttemptId,
            "offerDigest": request.offerDigest,
            "journalDigest": request.journalDigest,
            "stage": request.stage,
            "failureReason": request.failureReason,
            "targetState": "failed",
            "acceptedAt": now(),
        ], options: [.sortedKeys])
    }
}

actor SyntheticUpgradeSafetyStatusServer: UpgradeSafetyStatusReporting {
    private enum ServerError: Error { case unavailable }

    private let now: @Sendable () -> UInt64
    private var unavailable = false
    private var refusing = false
    private(set) var attempts: [Data] = []
    private var accepted: [UpgradeSafetyStatusV1] = []
    private var chainHead: [String: UpgradeSafetyStatusV1] = [:]

    init(now: @escaping @Sendable () -> UInt64) {
        self.now = now
    }

    func setUnavailable(_ flag: Bool) { unavailable = flag }
    func setRefusing(_ flag: Bool) { refusing = flag }
    func statuses() -> [UpgradeSafetyStatusV1] { accepted }

    func reportUpgradeSafetyStatus(_ body: Data) async throws -> UpgradeSafetyStatusDeliveryOutcome {
        attempts.append(body)
        if unavailable { throw ServerError.unavailable }
        if refusing { throw UpgradeSafetyStatusRefusedError() }
        let status = try UpgradeSafetyProtocolV1.decodeStatus(body)
        if let head = chainHead[status.deferralId] {
            if status.sequence <= head.sequence {
                guard accepted.contains(status) else { return .conflict }
                let receipt = try makeReceipt(for: status, acceptedAt: now())
                return .accepted(receipt, replayed: true)
            }
            guard status.sequence == head.sequence + 1,
                  status.previousStatusDigest == head.statusDigest,
                  UpgradeSafetyProtocolV1.validTransition(from: head.state, to: status.state)
            else { return .conflict }
            if status.state == .deferredBlockingProcess {
                guard status.deferralCount == head.deferralCount + 1 else { return .conflict }
            } else {
                guard status.deferralCount == head.deferralCount else { return .conflict }
            }
        } else {
            guard status.sequence == 0, status.state == .evaluating else { return .conflict }
        }
        chainHead[status.deferralId] = status
        accepted.append(status)
        let receipt = try makeReceipt(for: status, acceptedAt: now())
        return .accepted(receipt, replayed: false)
    }

    private func makeReceipt(
        for status: UpgradeSafetyStatusV1,
        acceptedAt: UInt64
    ) throws -> UpgradeSafetyReceiptV1 {
        var object: [String: Any] = [
            "schemaId": "urn:brewmdm:protocol:upgrade-safety-receipt:v1",
            "protocolVersion": UpgradeSafetyLimitsV1.protocolVersion,
            "deferralId": status.deferralId,
            "sequence": status.sequence,
            "statusDigest": status.statusDigest,
            "acceptedState": status.state.rawValue,
            "acceptedAt": acceptedAt,
        ]
        let preimage = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        object["receiptDigest"] = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: preimage))
        )
        let raw = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return try UpgradeSafetyProtocolV1.decodeReceipt(raw)
    }
}
