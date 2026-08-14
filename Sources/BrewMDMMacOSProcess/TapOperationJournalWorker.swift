import BrewMDMProtocol
import CryptoKit
import Foundation

// The coordinator owns the sole mutation boundary.  This narrow protocol is
// deliberately about the tap operation only: the journal supplies durable
// custody and the coordinator supplies current authority/policy/state checks
// and containment evidence.  Recovery has no launch method.
package protocol TapOperationContainmentCoordinating: Sendable {
    func prepare(_ offer: TapOperationOfferV1) async throws -> Data
    func reserveUnknownReport(for offer: TapOperationOfferV1) async throws -> Data
    func preStateChangedReport(
        for offer: TapOperationOfferV1, savedPreState: Data, fixedPlanBytes: Data
    ) async throws -> Data
    func launch(_ offer: TapOperationOfferV1, acceptedStartPreState: Data, fixedPlanBytes: Data) async throws -> Data
    func recover(
        _ offer: TapOperationOfferV1, reservedUnknownReport: Data
    ) async throws -> Data
    func deliver(_ durableReport: Data, offer: TapOperationOfferV1) async throws
}

package actor TapOperationJournalWorker: HomebrewRemoteTapWorkerRunning {
    private let journal: TapOperationJournal
    private let client: HomebrewRemoteOperationClient
    private let containment: any TapOperationContainmentCoordinating
    private let now: @Sendable () -> UInt64
    private let recorder: any TapAttemptEventRecording
    private var transitionInFlight = false

    package init(
        journal: TapOperationJournal,
        client: HomebrewRemoteOperationClient,
        containment: any TapOperationContainmentCoordinating,
        now: @escaping @Sendable () -> UInt64,
        recorder: any TapAttemptEventRecording = NoTapAttemptEventRecorder()
    ) {
        self.journal = journal
        self.client = client
        self.containment = containment
        self.now = now
        self.recorder = recorder
    }

    // A shared-worker cycle starts at most one tap transition. The transition
    // runs independently so a suspended boundary blocks successors, never the
    // next policy-convergence opportunity.
    package func drain() async -> Bool {
        do {
            guard !transitionInFlight else { return false }
            guard let record = try journal.recover() else { return true }
            startTransition(record)
            return false
        } catch {
            return false
        }
    }

    package func run(_ offer: TapOperationOfferV1, exactOfferBytes: Data) async -> Bool {
        do {
            guard !transitionInFlight else { return false }
            let record = try journal.receive(exactOfferBytes)
            guard try decodeTapOperationOfferV1(record.offer) == offer else {
                throw TapOperationJournalError.corrupt
            }
            startTransition(record)
            return true
        } catch {
            return false
        }
    }

    package func policyConvergenceOpportunity(
        _ action: @escaping @Sendable () async -> Void
    ) async throws {
        guard let coordinates = try journal.pendingAttemptCoordinates() else {
            await action()
            return
        }
        try recorder.record(operationID: coordinates.operationID, deliveryAttemptID: coordinates.deliveryAttemptID,
                            boundary: .policyConvergence, phase: .will)
        await action()
        try recorder.record(operationID: coordinates.operationID, deliveryAttemptID: coordinates.deliveryAttemptID,
                            boundary: .policyConvergence, phase: .did)
    }

    package func runThrowing(_ offer: TapOperationOfferV1, exactOfferBytes: Data) async throws -> Bool {
        var record = try journal.receive(exactOfferBytes)
        guard try decodeTapOperationOfferV1(record.offer) == offer else {
            throw TapOperationJournalError.corrupt
        }
        while record.state != .completed {
            record = try await advance(record)
        }
        try journal.retire(record)
        return true
    }

    package func drainThrowing() async throws -> Bool {
        guard var record = try journal.recover() else { return true }
        while record.state != .completed {
            record = try await advance(record)
        }
        try journal.retire(record)
        return true
    }

    private func startTransition(_ record: TapOperationJournalRecord) {
        transitionInFlight = true
        Task { [self] in
            defer { transitionInFlight = false }
            do {
                if record.state == .completed {
                    try journal.retire(record)
                } else {
                    _ = try await advance(record)
                }
            } catch {
                // The durable predecessor remains available for the next cycle.
            }
        }
    }

    @discardableResult
    private func advance(
        _ initial: TapOperationJournalRecord
    ) async throws -> TapOperationJournalRecord {
        var record = initial
        let offer = try decodeTapOperationOfferV1(record.offer)
        switch record.state {
            case .offerReceived:
                let preStateDigest: Data
                do {
                    preStateDigest = try await sideEffect(offer, .containmentPrepare) {
                        try await containment.prepare(offer)
                    }
                } catch let interruption as TapAttemptBoundaryInterruption {
                    throw interruption
                } catch {
                    record = try failureRecord(
                        offer: offer, record: record, stage: "prelaunch", reason: "policy-changed"
                    )
                    try journal.replace(record)
                    return record
                }
                let request = try acknowledgementRequest(offer, record: record)
                record = try TapOperationJournalRecord(
                    state: .acknowledgementPending, offer: record.offer,
                    acknowledgementRequest: request, savedStartPreState: preStateDigest
                )
                try journal.replace(record)
            case .acknowledgementPending:
                guard let request = record.acknowledgementRequest else {
                    throw TapOperationJournalError.corrupt
                }
                let exact = try await sideEffect(offer, .networkAck) {
                    try await client.acknowledgeExact(requestBytes: request)
                }
                record = try TapOperationJournalRecord(
                    state: .acknowledged, offer: record.offer,
                    acknowledgementRequest: request, acknowledgementReceipt: exact.bytes,
                    savedStartPreState: record.savedStartPreState
                )
                try journal.replace(record)
            case .acknowledged:
                guard let preStateDigest = record.savedStartPreState else {
                    throw TapOperationJournalError.corrupt
                }
                let fixedPlanBytes = try buildHomebrewDependencyPlanBytesV3(
                    operation: .tapAdd, target: .init(kind: .tap, identity: offer.tap.name), references: []
                )
                let request = try startRequest(offer, record: record, preStateDigest: preStateDigest)
                record = try TapOperationJournalRecord(
                    state: .startPending, offer: record.offer,
                    acknowledgementRequest: record.acknowledgementRequest,
                    acknowledgementReceipt: record.acknowledgementReceipt,
                    startRequest: request, fixedPlanBytes: fixedPlanBytes,
                    savedStartPreState: preStateDigest
                )
                try journal.replace(record)
            case .startPending:
                guard let request = record.startRequest else { throw TapOperationJournalError.corrupt }
                let exact = try await sideEffect(offer, .networkStart) {
                    try await client.startExact(requestBytes: request)
                }
                record = try TapOperationJournalRecord(
                    state: .startAuthorized, offer: record.offer,
                    acknowledgementRequest: record.acknowledgementRequest,
                    acknowledgementReceipt: record.acknowledgementReceipt,
                    startRequest: request, startReceipt: exact.bytes,
                    fixedPlanBytes: record.fixedPlanBytes, savedStartPreState: record.savedStartPreState
                )
                try journal.replace(record)
            case .startAuthorized:
                guard let saved = record.savedStartPreState,
                      let fixedPlanBytes = record.fixedPlanBytes else { throw TapOperationJournalError.corrupt }
                let unknown: Data
                do {
                    unknown = try await sideEffect(offer, .containmentReport) {
                        try await containment.reserveUnknownReport(for: offer)
                    }
                } catch let interruption as TapAttemptBoundaryInterruption {
                    throw interruption
                } catch {
                    record = try failureRecord(
                        offer: offer, record: record, stage: "post-start",
                        reason: "report-construction-or-reservation-unavailable"
                    )
                    try journal.replace(record)
                    return record
                }
                try validateReport(unknown, offer: offer)
                record = try TapOperationJournalRecord(
                    state: .launchIntent, offer: record.offer,
                    acknowledgementRequest: record.acknowledgementRequest,
                    acknowledgementReceipt: record.acknowledgementReceipt,
                    startRequest: record.startRequest, startReceipt: record.startReceipt,
                    fixedPlanBytes: record.fixedPlanBytes, savedStartPreState: record.savedStartPreState,
                    launchIntentReport: unknown
                )
                try journal.replace(record) // file + directory fsync is the irreversible boundary.
                let report = try await sideEffect(offer, .mutationLaunch) {
                    try await containment.launch(
                        offer, acceptedStartPreState: saved, fixedPlanBytes: fixedPlanBytes
                    )
                }
                try validateReport(report, offer: offer)
                record = try TapOperationJournalRecord(
                    state: .executed, offer: record.offer,
                    acknowledgementRequest: record.acknowledgementRequest,
                    acknowledgementReceipt: record.acknowledgementReceipt,
                    startRequest: record.startRequest, startReceipt: record.startReceipt,
                    fixedPlanBytes: record.fixedPlanBytes, savedStartPreState: record.savedStartPreState,
                    launchIntentReport: report
                )
                try journal.replace(record)
            case .launchIntent:
                guard let reserved = record.launchIntentReport else {
                    throw TapOperationJournalError.corrupt
                }
                let report = try await sideEffect(offer, .containmentReport) {
                    try await containment.recover(offer, reservedUnknownReport: reserved)
                }
                try validateReport(report, offer: offer)
                record = try TapOperationJournalRecord(
                    state: .executed, offer: record.offer,
                    acknowledgementRequest: record.acknowledgementRequest,
                    acknowledgementReceipt: record.acknowledgementReceipt,
                    startRequest: record.startRequest, startReceipt: record.startReceipt,
                    fixedPlanBytes: record.fixedPlanBytes, savedStartPreState: record.savedStartPreState,
                    launchIntentReport: report
                )
                try journal.replace(record)
            case .executed:
                guard record.launchIntentReport != nil else {
                    throw TapOperationJournalError.corrupt
                }
                let result = try resultRequest(offer, record: record)
                record = try TapOperationJournalRecord(
                    state: .resultPending, offer: record.offer,
                    acknowledgementRequest: record.acknowledgementRequest,
                    acknowledgementReceipt: record.acknowledgementReceipt,
                    startRequest: record.startRequest, startReceipt: record.startReceipt,
                    fixedPlanBytes: record.fixedPlanBytes, savedStartPreState: record.savedStartPreState,
                    launchIntentReport: record.launchIntentReport, result: result
                )
                try journal.replace(record)
            case .resultPending:
                guard let result = record.result else { throw TapOperationJournalError.corrupt }
                guard let report = record.launchIntentReport else { throw TapOperationJournalError.corrupt }
                // Result bytes are durable before report delivery or latch
                // clearance. A crash after clearance replays both idempotently.
                try await containment.deliver(report, offer: offer)
                let exact = try await sideEffect(offer, .networkResult) {
                    try await client.sendResultExact(resultBytes: result)
                }
                record = try TapOperationJournalRecord(
                    state: .completed, offer: record.offer,
                    acknowledgementRequest: record.acknowledgementRequest,
                    acknowledgementReceipt: record.acknowledgementReceipt,
                    startRequest: record.startRequest, startReceipt: record.startReceipt,
                    fixedPlanBytes: record.fixedPlanBytes, savedStartPreState: record.savedStartPreState,
                    launchIntentReport: record.launchIntentReport, result: result,
                    resultReceipt: exact.bytes
                )
                try journal.replace(record)
            case .failurePending:
                guard let failure = record.failure else { throw TapOperationJournalError.corrupt }
                let exact = try await sideEffect(offer, .networkFailure) {
                    try await client.sendFailureExact(requestBytes: failure)
                }
                record = try TapOperationJournalRecord(
                    state: .completed, offer: record.offer, failure: failure,
                    failureReceipt: exact.bytes
                )
                try journal.replace(record)
            case .completed:
                break
            }
        return record
    }

    private func acknowledgementRequest(
        _ offer: TapOperationOfferV1, record: TapOperationJournalRecord
    ) throws -> Data {
        try canonical(OperationAcknowledgementRequestV1(
            operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId,
            offerDigest: offer.offerDigest, journalDigest: record.custodyDigest,
            acknowledgedAt: now()
        ))
    }

    private func startRequest(
        _ offer: TapOperationOfferV1, record: TapOperationJournalRecord, preStateDigest: Data
    ) throws -> Data {
        return try canonical(OperationStartRequestV1(
            operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId,
            offerDigest: offer.offerDigest, journalDigest: record.custodyDigest,
            policyIdentity: offer.policyIdentity, preStateDigest: digest(preStateDigest), requestedAt: now()
        ))
    }

    private func resultRequest(_ offer: TapOperationOfferV1, record: TapOperationJournalRecord) throws -> Data {
        guard let reportBytes = record.launchIntentReport else { throw TapOperationJournalError.corrupt }
        let report = try decodeHomebrewContainmentReportV1(reportBytes)
        let empty = Data(SHA256.hash(data: Data()))
        let result = OperationResultV1(
            operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId,
            offerDigest: offer.offerDigest, journalDigest: record.custodyDigest,
            postStateDigest: report.postStateDigest,
            containmentReportDigest: digest(try canonicalHomebrewContainmentReportDigest(report)),
            outputManifest: .init(disposition: "not-captured", chunkDigests: [],
                aggregateDigest: digest(empty), redactedBytes: 0, truncated: false),
            completedAt: now()
        )
        return try canonical(result)
    }

    private func failureRecord(
        offer: TapOperationOfferV1, record: TapOperationJournalRecord, stage: String, reason: String
    ) throws -> TapOperationJournalRecord {
        let request = try JSONSerialization.data(withJSONObject: [
            "schemaId": "urn:brewmdm:protocol:operation-failure-request:v1",
            "protocolVersion": 1, "operationId": offer.operationId,
            "deliveryAttemptId": offer.deliveryAttemptId, "offerDigest": offer.offerDigest,
            "journalDigest": record.custodyDigest, "stage": stage,
            "failureReason": reason, "failedAt": now(),
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        _ = try decodeOperationFailureRequestV1(request)
        return try TapOperationJournalRecord(
            state: .failurePending, offer: record.offer,
            acknowledgementRequest: record.acknowledgementRequest,
            acknowledgementReceipt: record.acknowledgementReceipt,
            startRequest: record.startRequest, startReceipt: record.startReceipt,
            fixedPlanBytes: record.fixedPlanBytes, savedStartPreState: record.savedStartPreState,
            launchIntentReport: record.launchIntentReport, failure: request
        )
    }

    private func validateReport(_ bytes: Data, offer: TapOperationOfferV1) throws {
        let report = try decodeHomebrewContainmentReportV1(bytes)
        guard report.executionId == offer.operationId, report.operation == .tapAdd,
              report.target == .init(kind: .tap, identity: offer.tap.name)
        else { throw TapOperationJournalError.corrupt }
    }

    private func canonical<T: Codable>(_ value: T) throws -> Data {
        let raw = try JSONEncoder().encode(value)
        let object = try JSONSerialization.jsonObject(with: raw)
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func digest(_ bytes: Data) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes)
    }

    private func sideEffect<T>(
        _ offer: TapOperationOfferV1, _ boundary: TapAttemptBoundary,
        _ body: () async throws -> T
    ) async throws -> T {
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
                            boundary: boundary, phase: .will)
        let result = try await body()
        try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
                            boundary: boundary, phase: .did)
        return result
    }
}
