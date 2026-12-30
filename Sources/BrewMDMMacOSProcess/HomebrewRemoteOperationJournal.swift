import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

package enum HomebrewRemoteOperationJournalError: Error, Equatable, Sendable {
    case unavailable
    case corrupt
    case conflict
    case unsupportedRecoveryVersion
}

package enum OperationPresentationTransactionBoundary: Sendable {
    case beforeJournalReplace
    case afterJournalReplace
    case afterHistoryApply
}

// This is the only on-disk representation. Its typed record remains replay
// evidence: nothing in this type starts a Homebrew process.
package struct JournalEnvelopeV1: Codable, Sendable {
    private static let schemaID = "urn:brewmdm:macos-operation-journal-envelope:v1"
    package let schema: String
    package let version: UInt64
    package let record: Data
    package let offer: Data
    package let preflightRecord: Data?
    package let acknowledgementRequest: Data?
    package let acknowledgementReceipt: Data?
    package let startRequest: Data?
    package let startReceipt: Data?
    package let recoveryContext: Data?
    package let report: Data?
  package let outputManifest: Data?
  package let outputChunk: Data?
  package let outputChunkReceipt: Data?
    package let resultPriorRecord: Data?
    package let result: Data?
    package let resultReceipt: Data?
    package let failureRequest: Data?
    package let failureReceipt: Data?
    package let integrity: Data

    package init(
        record: Data, offer: Data, preflightRecord: Data? = nil,
        acknowledgementRequest: Data? = nil, acknowledgementReceipt: Data? = nil,
        startRequest: Data? = nil, startReceipt: Data? = nil, recoveryContext: Data? = nil,
    report: Data? = nil, outputManifest: Data? = nil, outputChunk: Data? = nil,
    outputChunkReceipt: Data? = nil, resultPriorRecord: Data? = nil, result: Data? = nil,
        resultReceipt: Data? = nil, failureRequest: Data? = nil, failureReceipt: Data? = nil
    ) throws {
        schema = Self.schemaID
        version = 1
        self.record = record
        self.offer = offer
        self.preflightRecord = preflightRecord
        self.acknowledgementRequest = acknowledgementRequest
        self.acknowledgementReceipt = acknowledgementReceipt
        self.startRequest = startRequest
        self.startReceipt = startReceipt
        self.recoveryContext = recoveryContext
        self.report = report
    self.outputManifest = outputManifest
    self.outputChunk = outputChunk
    self.outputChunkReceipt = outputChunkReceipt
        self.resultPriorRecord = resultPriorRecord
        self.result = result
        self.resultReceipt = resultReceipt
        self.failureRequest = failureRequest
        self.failureReceipt = failureReceipt
        integrity = try Self.integrity(
            schema: schema, version: version, record: record, offer: offer,
            preflightRecord: preflightRecord,
            acknowledgementRequest: acknowledgementRequest,
            acknowledgementReceipt: acknowledgementReceipt, startRequest: startRequest,
            startReceipt: startReceipt, recoveryContext: recoveryContext,
      report: report, outputManifest: outputManifest, outputChunk: outputChunk,
      outputChunkReceipt: outputChunkReceipt, resultPriorRecord: resultPriorRecord,
            result: result, resultReceipt: resultReceipt,
            failureRequest: failureRequest, failureReceipt: failureReceipt
        )
        try validate()
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema, version, record, offer, preflightRecord, acknowledgementRequest
        case acknowledgementReceipt, startRequest, startReceipt, recoveryContext
    case report, outputManifest, outputChunk, outputChunkReceipt, resultPriorRecord, result
    case resultReceipt, failureRequest, failureReceipt, integrity
    }

    fileprivate static func validateOuterJSON(_ data: Data) throws {
        guard UInt64(data.count) <= maximumEncodedBytes,
              let text = String(data: data, encoding: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == Set(CodingKeys.allCases.map(\.rawValue))
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        let expression = try NSRegularExpression(
            pattern: #""([^"\\]*)"\s*:"#
        )
        let range = NSRange(text.startIndex..., in: text)
        let keys = expression.matches(in: text, range: range).compactMap { match -> String? in
            guard let keyRange = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[keyRange])
        }
        guard keys.count == CodingKeys.allCases.count,
              Set(keys) == Set(CodingKeys.allCases.map(\.rawValue))
        else { throw HomebrewRemoteOperationJournalError.corrupt }
    }

    package static let maximumEncodedBytes: UInt64 = {
        let message = OperationTransportLimitsV1.messageIngressBytes
        let rawDataBounds: [CodingKeys: UInt64] = [
            .record: message,
            .offer: OperationTransportLimitsV1.offerIngressBytes,
            .preflightRecord: message,
            .acknowledgementRequest: message,
            .acknowledgementReceipt: message,
            .startRequest: message,
            .startReceipt: message,
            .recoveryContext: message,
            .report: HomebrewContainmentReportV1Limits.ingressBytes,
      .outputManifest: OperationOutputLimitsV1.ingressBytes,
      .outputChunk: OperationOutputLimitsV1.ingressBytes,
      .outputChunkReceipt: OperationOutputLimitsV1.ingressBytes,
            .resultPriorRecord: message,
            .result: message,
            .resultReceipt: message,
            .failureRequest: message,
            .failureReceipt: message,
            .integrity: CommandLimitsV1.digestBytes,
        ]
        func encodedDataBytes(_ rawBytes: UInt64) -> UInt64 {
            // Foundation encodes Data as a quoted, padded base64 JSON string.
            2 + 4 * ((rawBytes + 2) / 3)
        }
        // The fixed schema identifier contains no JSON-escaped characters.
        let encodedSchema = UInt64(schemaID.utf8.count) + 2
        var total: UInt64 = 2 // outer braces
        for (index, key) in CodingKeys.allCases.enumerated() {
            if index > 0 { total += 1 } // comma
            total += UInt64(key.rawValue.utf8.count) + 3 // quoted key and colon
            switch key {
            case .schema:
                total += encodedSchema
            case .version:
                total += UInt64(String(UInt64.max).utf8.count)
            default:
                total += encodedDataBytes(rawDataBounds[key]!)
            }
        }
        return total
    }()

    // A captured manifest is evidence that a redacted summary was retained for
    // delivery.  It cannot become result evidence until the exact retained
    // chunk has an authenticated receipt from the control plane.
    fileprivate static func requireDeliveredOutputReceipt(
        manifestBytes: Data,
        chunkBytes: Data?,
        receiptBytes: Data?,
        journal: OperationJournalRecordV1
    ) throws {
        let manifest = try decodeOperationOutputManifestV1(manifestBytes)
        guard ["captured", "truncated"].contains(manifest.disposition),
              journal.outputCaptureStarted,
              let chunkBytes,
              let receiptBytes
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        let chunk = try decodeOperationOutputChunkV1(chunkBytes)
        guard verifyOperationOutputManifestV1(
            manifest,
            chunks: [chunk],
            expectedOperationId: journal.operationId,
            expectedDeliveryAttemptId: journal.deliveryAttemptId,
            expectedOfferDigest: journal.offerDigest
        ) else { throw HomebrewRemoteOperationJournalError.corrupt }
        let receipt = try decodeOperationOutputChunkReceiptV1(receiptBytes)
        guard receipt.operationId == chunk.operationId,
              receipt.deliveryAttemptId == chunk.deliveryAttemptId,
              receipt.offerDigest == chunk.offerDigest,
              receipt.ordinal == chunk.ordinal,
              receipt.payloadDigest == chunk.payloadDigest,
              journal.nextOutputOrdinal == chunk.ordinal + 1
        else { throw HomebrewRemoteOperationJournalError.corrupt }
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard Set(container.allKeys) == Set(CodingKeys.allCases) else {
            throw HomebrewRemoteOperationJournalError.corrupt
        }
        schema = try container.decode(String.self, forKey: .schema)
        version = try container.decode(UInt64.self, forKey: .version)
        record = try container.decode(Data.self, forKey: .record)
        offer = try container.decode(Data.self, forKey: .offer)
        preflightRecord = try Self.decodeOptionalData(container, key: .preflightRecord)
        acknowledgementRequest = try Self.decodeOptionalData(
            container, key: .acknowledgementRequest
        )
        acknowledgementReceipt = try Self.decodeOptionalData(
            container, key: .acknowledgementReceipt
        )
        startRequest = try Self.decodeOptionalData(container, key: .startRequest)
        startReceipt = try Self.decodeOptionalData(container, key: .startReceipt)
        recoveryContext = try Self.decodeOptionalData(container, key: .recoveryContext)
        report = try Self.decodeOptionalData(container, key: .report)
    outputManifest = try Self.decodeOptionalData(container, key: .outputManifest)
    outputChunk = try Self.decodeOptionalData(container, key: .outputChunk)
    outputChunkReceipt = try Self.decodeOptionalData(container, key: .outputChunkReceipt)
        resultPriorRecord = try Self.decodeOptionalData(container, key: .resultPriorRecord)
        result = try Self.decodeOptionalData(container, key: .result)
        resultReceipt = try Self.decodeOptionalData(container, key: .resultReceipt)
        failureRequest = try Self.decodeOptionalData(container, key: .failureRequest)
        failureReceipt = try Self.decodeOptionalData(container, key: .failureReceipt)
        integrity = try container.decode(Data.self, forKey: .integrity)
        try validate()
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(version, forKey: .version)
        try container.encode(record, forKey: .record)
        try container.encode(offer, forKey: .offer)
        try Self.encodeOptionalData(preflightRecord, &container, key: .preflightRecord)
        try Self.encodeOptionalData(
            acknowledgementRequest, &container, key: .acknowledgementRequest
        )
        try Self.encodeOptionalData(acknowledgementReceipt, &container, key: .acknowledgementReceipt)
        try Self.encodeOptionalData(startRequest, &container, key: .startRequest)
        try Self.encodeOptionalData(startReceipt, &container, key: .startReceipt)
        try Self.encodeOptionalData(recoveryContext, &container, key: .recoveryContext)
        try Self.encodeOptionalData(report, &container, key: .report)
    try Self.encodeOptionalData(outputManifest, &container, key: .outputManifest)
    try Self.encodeOptionalData(outputChunk, &container, key: .outputChunk)
    try Self.encodeOptionalData(outputChunkReceipt, &container, key: .outputChunkReceipt)
        try Self.encodeOptionalData(resultPriorRecord, &container, key: .resultPriorRecord)
        try Self.encodeOptionalData(result, &container, key: .result)
        try Self.encodeOptionalData(resultReceipt, &container, key: .resultReceipt)
        try Self.encodeOptionalData(failureRequest, &container, key: .failureRequest)
        try Self.encodeOptionalData(failureReceipt, &container, key: .failureReceipt)
        try container.encode(integrity, forKey: .integrity)
    }

    package func validate() throws {
    let expectedIntegrity = try Self.integrity(
      schema: schema, version: version, record: record,
                offer: offer, preflightRecord: preflightRecord,
                acknowledgementRequest: acknowledgementRequest,
                acknowledgementReceipt: acknowledgementReceipt, startRequest: startRequest,
                startReceipt: startReceipt, recoveryContext: recoveryContext, report: report,
      outputManifest: outputManifest, outputChunk: outputChunk,
      outputChunkReceipt: outputChunkReceipt, resultPriorRecord: resultPriorRecord, result: result,
                resultReceipt: resultReceipt, failureRequest: failureRequest,
                failureReceipt: failureReceipt)
        guard schema == Self.schemaID, version == 1,
              integrity == expectedIntegrity
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        let journal = try decodeOperationJournalRecordV1(record)
        let decodedOffer = try decodeOperationOfferV1(offer)
        guard journal.operationId == decodedOffer.operationId,
              journal.deliveryAttemptId == decodedOffer.deliveryAttemptId,
              journal.offerDigest == decodedOffer.offerDigest,
              journal.targetBinding == decodedOffer.targetBinding,
              journal.policyIdentity == decodedOffer.policyIdentity
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        if let preflightRecord {
            let retained = try decodeOperationJournalRecordV1(preflightRecord)
            guard retained.operationId == journal.operationId,
                  retained.deliveryAttemptId == journal.deliveryAttemptId,
                  retained.offerDigest == journal.offerDigest,
                  retained.targetBinding == journal.targetBinding,
                  retained.policyIdentity == journal.policyIdentity,
                  retained.phase == "preflight-accepted",
                  retained.terminalDisposition == nil
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
        if let acknowledgementRequest {
            guard let preflightRecord else { throw HomebrewRemoteOperationJournalError.corrupt }
            let request = try decodeOperationAcknowledgementRequestV1(acknowledgementRequest)
            guard request.operationId == journal.operationId,
                  request.deliveryAttemptId == journal.deliveryAttemptId,
                  request.offerDigest == journal.offerDigest,
        request.journalDigest
          == digest(
            .journalRecord(
                    try decodeOperationJournalRecordV1(preflightRecord)
                  ))
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
        if let acknowledgementReceipt {
            guard let acknowledgementRequest else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
            let request = try decodeOperationAcknowledgementRequestV1(acknowledgementRequest)
            let receipt = try decodeOperationAcknowledgementReceiptV1(acknowledgementReceipt)
            guard receipt.operationId == journal.operationId,
                  receipt.deliveryAttemptId == journal.deliveryAttemptId,
                  receipt.offerDigest == journal.offerDigest,
                  receipt.journalDigest == request.journalDigest
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
        if let startRequest {
            guard let preflightRecord else { throw HomebrewRemoteOperationJournalError.corrupt }
            let request = try decodeOperationStartRequestV1(startRequest)
            guard request.operationId == journal.operationId,
                  request.deliveryAttemptId == journal.deliveryAttemptId,
                  request.offerDigest == journal.offerDigest,
                  request.policyIdentity == journal.policyIdentity,
                  request.preStateDigest == journal.preStateDigest,
        request.journalDigest
          == digest(
            .journalRecord(
                    try decodeOperationJournalRecordV1(preflightRecord)
                  ))
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
        if let startReceipt {
            guard startRequest != nil else { throw HomebrewRemoteOperationJournalError.corrupt }
            let receipt = try decodeOperationStartReceiptV1(startReceipt)
            guard receipt.operationId == journal.operationId,
                  receipt.deliveryAttemptId == journal.deliveryAttemptId,
                  receipt.offerDigest == journal.offerDigest,
                  receipt.policyIdentity == journal.policyIdentity,
                  journal.startReceiptDigest == digest(.startReceipt(receipt))
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
        let needsRecoveryContext = !(journal.phase == "terminal"
            && journal.terminalDisposition == "completed"
            && result != nil && resultReceipt != nil)
        if let recoveryContext, needsRecoveryContext {
            if Self.hasExplicitUnsupportedV1State(recoveryContext)
            {
                // The outer envelope, record, and offer remain validated below.
                // The incompatible state is never recovered or terminalized.
            } else {
                let context = try HomebrewContainmentRemoteRecoveryContext(
                    canonicalBytes: recoveryContext
                )
                guard let preStateDigest = journal.preStateDigest else {
                    throw HomebrewRemoteOperationJournalError.corrupt
                }
                let decodedPreStateDigest =
                    try DeviceAuthenticationProtocolV2
                    .decodeCanonicalBase64URL(
                        preStateDigest,
                        expectedByteCount: Int(CommandLimitsV1.digestBytes)
                    )
                guard context.plan.operation == decodedOffer.operation,
                      context.plan.target == decodedOffer.target,
                      context.preStateDigest == decodedPreStateDigest
                else { throw HomebrewRemoteOperationJournalError.corrupt }
            }
        }
        if let report {
            let value = try decodeHomebrewContainmentReportV1(report)
            let canonicalDigest = try reportDigest(value)
            guard value.executionId == journal.operationId,
                  value.operation.rawValue == decodedOffer.operation.rawValue,
                  value.target == HomebrewContainmentTargetV1(decodedOffer.target),
                  value.effectiveRevision == decodedOffer.policyIdentity.effectiveRevision,
        value.authenticatedEnvelopeDigest
          == decodedOffer.policyIdentity.authenticatedEnvelopeDigest,
                  journal.containmentReportDigest == canonicalDigest,
                  journal.preStateDigest == nil || value.preStateDigest == journal.preStateDigest
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
    if let outputManifest {
      guard journal.outputCaptureStarted,
        let report,
        let outputChunk,
        let manifest = try? decodeOperationOutputManifestV1(outputManifest),
        let chunk = try? decodeOperationOutputChunkV1(outputChunk),
        verifyOperationOutputManifestV1(
          manifest,
          chunks: [chunk],
          expectedOperationId: journal.operationId,
          expectedDeliveryAttemptId: journal.deliveryAttemptId,
          expectedOfferDigest: journal.offerDigest
        ),
        (try? decodeHomebrewContainmentReportV1(report)) != nil
      else { throw HomebrewRemoteOperationJournalError.corrupt }
      if let outputChunkReceipt {
        try Self.requireDeliveredOutputReceipt(
          manifestBytes: outputManifest, chunkBytes: outputChunk,
          receiptBytes: outputChunkReceipt, journal: journal
        )
      } else if journal.nextOutputOrdinal != chunk.ordinal {
        throw HomebrewRemoteOperationJournalError.corrupt
      }
      if result != nil {
        try Self.requireDeliveredOutputReceipt(
          manifestBytes: outputManifest, chunkBytes: outputChunk,
          receiptBytes: outputChunkReceipt, journal: journal
        )
      }
    } else if outputChunk != nil || outputChunkReceipt != nil {
      throw HomebrewRemoteOperationJournalError.corrupt
    }
        if let result {
            guard let resultPriorRecord else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
            let prior = try decodeOperationJournalRecordV1(resultPriorRecord)
            let value = try decodeOperationResultV1(result)
            guard value.operationId == journal.operationId,
                  value.deliveryAttemptId == journal.deliveryAttemptId,
                  value.offerDigest == journal.offerDigest,
                  value.containmentReportDigest == journal.containmentReportDigest,
                  value.journalDigest == digest(.journalRecord(prior)),
                  prior.operationId == journal.operationId,
                  prior.deliveryAttemptId == journal.deliveryAttemptId,
                  prior.offerDigest == journal.offerDigest,
                  prior.phase == "terminal",
                  prior.terminalDisposition == "report-pending",
                  prior.containmentReportDigest == journal.containmentReportDigest,
                  journal.resultDigest == digest(.result(value))
            else { throw HomebrewRemoteOperationJournalError.corrupt }
            if let report {
                let storedReport = try decodeHomebrewContainmentReportV1(report)
                guard storedReport.postStateDigest == value.postStateDigest else {
                    throw HomebrewRemoteOperationJournalError.corrupt
                }
            }
            let retainedManifest: OperationOutputManifestV1
            if let outputManifest {
                retainedManifest = try decodeOperationOutputManifestV1(outputManifest)
            } else {
                guard !journal.outputCaptureStarted else {
                    throw HomebrewRemoteOperationJournalError.corrupt
                }
                retainedManifest = OperationOutputManifestV1(
                    disposition: "not-captured",
                    chunkDigests: [],
                    aggregateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                        Data(SHA256.hash(data: Data()))
                    ),
                    redactedBytes: 0,
                    truncated: false
                )
            }
            guard value.outputManifest == retainedManifest else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
        }
        if let resultReceipt {
            guard let result else { throw HomebrewRemoteOperationJournalError.corrupt }
            let receipt = try decodeOperationResultReceiptV1(resultReceipt)
            let value = try decodeOperationResultV1(result)
            let outputManifestDigest = digest(.outputManifest(value.outputManifest))
            guard receipt.operationId == value.operationId,
                  receipt.deliveryAttemptId == value.deliveryAttemptId,
                  receipt.offerDigest == value.offerDigest,
                  receipt.containmentReportDigest == value.containmentReportDigest,
                  receipt.outputManifestDigest == outputManifestDigest
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
        if let failureRequest {
            let request = try decodeOperationFailureRequestV1(failureRequest)
      let expectedStage =
        journal.terminalDisposition == "prelaunch-failed"
                ? "prelaunch" : "post-start"
            guard journal.phase == "terminal",
                  ["prelaunch-failed", "post-start-failed"].contains(
                    journal.terminalDisposition ?? ""
                  ),
                  request.operationId == journal.operationId,
                  request.deliveryAttemptId == journal.deliveryAttemptId,
                  request.offerDigest == journal.offerDigest,
                  request.journalDigest == digest(.journalRecord(journal)),
                  request.stage == expectedStage,
                  request.failureReason == journal.failureReason
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
        if let failureReceipt {
            guard let failureRequest else { throw HomebrewRemoteOperationJournalError.corrupt }
            let request = try decodeOperationFailureRequestV1(failureRequest)
            let receipt = try decodeOperationFailureReceiptV1(failureReceipt)
            guard receipt.operationId == request.operationId,
                  receipt.deliveryAttemptId == request.deliveryAttemptId,
                  receipt.offerDigest == request.offerDigest,
                  receipt.journalDigest == request.journalDigest,
                  receipt.stage == request.stage,
                  receipt.failureReason == request.failureReason
            else { throw HomebrewRemoteOperationJournalError.corrupt }
        }
        try validatePhase(journal)
        if needsRecoveryContext, let recoveryContext,
           Self.hasExplicitUnsupportedV1State(recoveryContext)
        {
            throw HomebrewRemoteOperationJournalError.unsupportedRecoveryVersion
        }
    }

    // This is a classifier only. The frame remains invalid for recovery; a
    // known old journal must stop safely without becoming terminal evidence.
    fileprivate static func hasExplicitUnsupportedV1State(_ bytes: Data) -> Bool {
        guard UInt64(bytes.count) <= OperationTransportLimitsV1.messageIngressBytes else {
            return false
        }
        var cursor = bytes.startIndex
        func frame(_ source: Data, cursor: inout Data.Index) -> Data? {
            let lengthBytes = Int(HomebrewContainmentReportV1Limits.frameLengthBytes)
            guard source.distance(from: cursor, to: source.endIndex) >= lengthBytes else {
                return nil
            }
            guard lengthBytes <= MemoryLayout<UInt64>.size else { return nil }
            var count: UInt64 = 0
            for _ in 0 ..< lengthBytes {
                count = (count << UInt8.bitWidth) | UInt64(source[cursor])
                cursor = source.index(after: cursor)
            }
            guard count <= UInt64(source.distance(from: cursor, to: source.endIndex)) else {
                return nil
            }
            let end = source.index(cursor, offsetBy: Int(count))
            defer { cursor = end }
            return Data(source[cursor ..< end])
        }
        guard frame(bytes, cursor: &cursor)
                == Data("brewmdm.remote-start-recovery-context/v1".utf8),
              frame(bytes, cursor: &cursor) != nil,
              let stateBytes = frame(bytes, cursor: &cursor)
        else { return false }
        var stateCursor = stateBytes.startIndex
        return frame(stateBytes, cursor: &stateCursor)
            == Data("brewmdm.homebrew-authoritative-state-recovery/v1".utf8)
    }

  private static func integrity(
    schema: String, version: UInt64, record: Data, offer: Data,
        preflightRecord: Data?, acknowledgementRequest: Data?,
        acknowledgementReceipt: Data?, startRequest: Data?, startReceipt: Data?,
    recoveryContext: Data?, report: Data?, outputManifest: Data?, outputChunk: Data?,
    outputChunkReceipt: Data?, resultPriorRecord: Data?, result: Data?,
    resultReceipt: Data?, failureRequest: Data?, failureReceipt: Data?
  ) throws -> Data {
        struct Unsigned: Encodable {
      let schema: String
      let version: UInt64
      let record: Data
      let offer: Data
      let preflightRecord: Data?
      let acknowledgementRequest: Data?
      let acknowledgementReceipt: Data?
      let startRequest: Data?
      let startReceipt: Data?
      let recoveryContext: Data?
      let report: Data?
      let outputManifest: Data?
      let outputChunk: Data?
      let outputChunkReceipt: Data?
      let resultPriorRecord: Data?
      let result: Data?
      let resultReceipt: Data?
      let failureRequest: Data?
      let failureReceipt: Data?
      enum Keys: String, CodingKey {
        case schema, version, record, offer, preflightRecord, acknowledgementRequest,
          acknowledgementReceipt, startRequest, startReceipt, recoveryContext, report,
          outputManifest, outputChunk, outputChunkReceipt, resultPriorRecord, result, resultReceipt,
          failureRequest, failureReceipt
      }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: Keys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(version, forKey: .version)
        try c.encode(record, forKey: .record)
        try c.encode(offer, forKey: .offer)
                try JournalEnvelopeV1.encodeOptionalData(preflightRecord, &c, key: .preflightRecord)
        try JournalEnvelopeV1.encodeOptionalData(
          acknowledgementRequest, &c, key: .acknowledgementRequest)
        try JournalEnvelopeV1.encodeOptionalData(
          acknowledgementReceipt, &c, key: .acknowledgementReceipt)
                try JournalEnvelopeV1.encodeOptionalData(startRequest, &c, key: .startRequest)
                try JournalEnvelopeV1.encodeOptionalData(startReceipt, &c, key: .startReceipt)
                try JournalEnvelopeV1.encodeOptionalData(recoveryContext, &c, key: .recoveryContext)
                try JournalEnvelopeV1.encodeOptionalData(report, &c, key: .report)
        try JournalEnvelopeV1.encodeOptionalData(outputManifest, &c, key: .outputManifest)
        try JournalEnvelopeV1.encodeOptionalData(outputChunk, &c, key: .outputChunk)
        try JournalEnvelopeV1.encodeOptionalData(outputChunkReceipt, &c, key: .outputChunkReceipt)
                try JournalEnvelopeV1.encodeOptionalData(resultPriorRecord, &c, key: .resultPriorRecord)
                try JournalEnvelopeV1.encodeOptionalData(result, &c, key: .result)
                try JournalEnvelopeV1.encodeOptionalData(resultReceipt, &c, key: .resultReceipt)
                try JournalEnvelopeV1.encodeOptionalData(failureRequest, &c, key: .failureRequest)
                try JournalEnvelopeV1.encodeOptionalData(failureReceipt, &c, key: .failureReceipt)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return Data(
      SHA256.hash(
        data: try encoder.encode(
          Unsigned(
            schema: schema, version: version, record: record, offer: offer,
            preflightRecord: preflightRecord, acknowledgementRequest: acknowledgementRequest,
            acknowledgementReceipt: acknowledgementReceipt, startRequest: startRequest,
            startReceipt: startReceipt, recoveryContext: recoveryContext, report: report,
            outputManifest: outputManifest, outputChunk: outputChunk,
            outputChunkReceipt: outputChunkReceipt, resultPriorRecord: resultPriorRecord,
            result: result, resultReceipt: resultReceipt, failureRequest: failureRequest,
            failureReceipt: failureReceipt))))
    }

    private func digest(_ message: OperationMessageV1) -> String? {
        guard let data = try? hashOperationV1(message) else { return nil }
        return DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(data)
    }

    private func reportDigest(_ report: HomebrewContainmentReportV1) throws -> String {
        try encodeHomebrewContainmentReportDigestV1(
            canonicalHomebrewContainmentReportDigest(report)
        )
    }

    private func validatePhase(_ journal: OperationJournalRecordV1) throws {
        let hasPreflight = preflightRecord != nil
        let hasAcknowledgementRequest = acknowledgementRequest != nil
        let hasAcknowledgement = acknowledgementReceipt != nil
        let hasStartRequest = startRequest != nil
        let hasStart = startReceipt != nil
        let hasRecoveryContext = recoveryContext != nil
        let hasReport = report != nil
    let hasOutputManifest = outputManifest != nil
    let hasOutputChunk = outputChunk != nil
    let hasOutputChunkReceipt = outputChunkReceipt != nil
        let hasResultPriorRecord = resultPriorRecord != nil
        let hasResult = result != nil
        let hasResultReceipt = resultReceipt != nil
        let hasFailureRequest = failureRequest != nil
        let hasFailureReceipt = failureReceipt != nil
    guard hasOutputManifest == hasOutputChunk,
      !hasOutputChunkReceipt || hasOutputChunk
    else { throw HomebrewRemoteOperationJournalError.corrupt }
        switch (journal.phase, journal.terminalDisposition) {
        case ("received", nil):
            guard !hasPreflight, !hasAcknowledgementRequest, !hasAcknowledgement,
        !hasStartRequest, !hasStart, !hasRecoveryContext, !hasReport, !hasResultPriorRecord,
        !hasResult,
        !hasResultReceipt, !hasFailureRequest, !hasFailureReceipt
      else { throw HomebrewRemoteOperationJournalError.corrupt }
        case ("preflight-accepted", nil):
            guard hasPreflight, hasAcknowledgementRequest,
                  hasAcknowledgement == hasStartRequest,
        !hasStart, hasRecoveryContext, !hasReport, !hasResultPriorRecord, !hasResult,
        !hasResultReceipt,
        !hasFailureRequest, !hasFailureReceipt
      else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
        case ("start-accepted", nil):
            guard hasPreflight, hasAcknowledgementRequest, hasAcknowledgement,
                  hasStartRequest, hasStart, !hasReport, !hasResultPriorRecord, !hasResult,
        !hasResultReceipt, !hasFailureRequest, !hasFailureReceipt
      else { throw HomebrewRemoteOperationJournalError.corrupt }
        case ("terminal", "prelaunch-failed"):
            guard !hasStart, !hasReport, !hasResultPriorRecord, !hasResult, !hasResultReceipt,
        hasFailureRequest
      else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
        case ("terminal", "post-start-failed"):
            guard hasPreflight, hasAcknowledgementRequest, hasAcknowledgement,
        hasStartRequest, hasStart, hasRecoveryContext, !hasReport, !hasResultPriorRecord,
        !hasResult,
        !hasResultReceipt, hasFailureRequest
      else { throw HomebrewRemoteOperationJournalError.corrupt }
        case ("terminal", "report-pending"):
      let startedPath =
        hasPreflight && hasAcknowledgementRequest && hasAcknowledgement
                && hasStartRequest && hasStart
      let noStartPath =
        !hasPreflight && !hasAcknowledgementRequest && !hasAcknowledgement
                && !hasStartRequest && !hasStart && !hasRecoveryContext
            let noStartReport = try isNoStartReportOutcome(report)
      guard startedPath || (noStartPath && noStartReport), hasReport, !hasResultPriorRecord,
        !hasResult,
        !hasResultReceipt, !hasFailureRequest, !hasFailureReceipt
      else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
        case ("terminal", "result-pending"):
      let startedPath =
        hasPreflight && hasAcknowledgementRequest && hasAcknowledgement
                && hasStartRequest && hasStart
      let noStartPath =
        !hasPreflight && !hasAcknowledgementRequest && !hasAcknowledgement
                && !hasStartRequest && !hasStart && !hasRecoveryContext
            let noStartReport = try isNoStartReportOutcome(report)
      guard startedPath || (noStartPath && noStartReport), hasReport, hasResultPriorRecord,
        hasResult,
        !hasResultReceipt, !hasFailureRequest, !hasFailureReceipt
      else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
        case ("terminal", "completed"):
      let startedPath =
        hasPreflight && hasAcknowledgementRequest && hasAcknowledgement
                && hasStartRequest && hasStart
      let noStartPath =
        !hasPreflight && !hasAcknowledgementRequest && !hasAcknowledgement
                && !hasStartRequest && !hasStart && !hasRecoveryContext
            let noStartReport = try isNoStartReportOutcome(report)
      guard startedPath || (noStartPath && noStartReport), hasReport, hasResultPriorRecord,
        hasResult,
        hasResultReceipt, !hasFailureRequest, !hasFailureReceipt
      else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
        default:
            throw HomebrewRemoteOperationJournalError.corrupt
        }
    }

    private func isNoStartReportOutcome(_ bytes: Data?) throws -> Bool {
        guard let bytes else { return false }
        switch try decodeHomebrewContainmentReportV1(bytes).outcome {
        case .policyUnavailableOrCorrupt, .targetDenied, .predictionUnavailableOrAmbiguous,
             .predictedMemberDenied, .preStateChanged:
            return true
        default:
            return false
        }
    }

    private static func decodeOptionalData(
        _ container: KeyedDecodingContainer<CodingKeys>, key: CodingKeys
    ) throws -> Data? {
        guard container.contains(key) else { throw HomebrewRemoteOperationJournalError.corrupt }
        return try container.decodeNil(forKey: key) ? nil : container.decode(Data.self, forKey: key)
    }

    private static func encodeOptionalData<Key: CodingKey>(
        _ value: Data?, _ container: inout KeyedEncodingContainer<Key>, key: Key
    ) throws {
    if let value {
      try container.encode(value, forKey: key)
    } else {
      try container.encodeNil(forKey: key)
    }
    }
}

package final class DarwinHomebrewRemoteOperationJournal: @unchecked Sendable {
    private let url: URL
    private let directory: URL
    private let ownerUID: uid_t
    private let lock = NSLock()
    private let presentationFault: @Sendable (OperationPresentationTransactionBoundary) throws -> Void
    private let presentationHistoryName = "operation-presentation-history.v1"
    private let presentationMarkerName = ".operation-presentation-history.pending.v1"
    let refusals: HomebrewReportRefusals
    package init(reportGivenUp: @escaping @Sendable () -> Void = {}) {
        directory = URL(filePath: "/private/var/db/brewmdm", directoryHint: .isDirectory)
        url = directory.appending(path: "homebrew-remote-operation.v1")
        ownerUID = getuid()
        presentationFault = { _ in }
        refusals = HomebrewReportRefusals(
            directory: directory, name: "homebrew-remote-operation.given-up", onGiveUp: reportGivenUp
        )
    }
    package init(
        testDirectory: String,
        presentationFault: @escaping @Sendable (OperationPresentationTransactionBoundary) throws -> Void = { _ in }
    ) {
        directory = URL(filePath: testDirectory, directoryHint: .isDirectory)
        url = directory.appending(path: "homebrew-remote-operation.v1")
        ownerUID = getuid()
        self.presentationFault = presentationFault
        refusals = HomebrewReportRefusals(
            directory: directory, name: "homebrew-remote-operation.given-up", onGiveUp: {}
        )
        // The test seam receives a freshly-created scratch directory. Make its
        // intended security contract explicit before exercising store behavior.
        _ = chmod(directory.path, S_IRWXU)
    }

    package func read() throws -> JournalEnvelopeV1? {
        try lock.withLock {
            do {
                try verifyDirectory()
                try recoverPresentationHistory()
                guard let bytes = try readFileIfPresent() else { return nil }
                try JournalEnvelopeV1.validateOuterJSON(bytes)
                let envelope = try JSONDecoder().decode(JournalEnvelopeV1.self, from: bytes)
                try envelope.validate()
                return envelope
            } catch let error as HomebrewRemoteOperationJournalError {
                throw error
            } catch {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
        }
    }

    package func write(_ envelope: JournalEnvelopeV1) throws {
        try lock.withLock {
            do {
                try envelope.validate()
                try ensureDirectory()
                try recoverPresentationHistory()
                _ = try verifyFileIfPresent()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let bytes = try encoder.encode(envelope)
                guard UInt64(bytes.count) <= JournalEnvelopeV1.maximumEncodedBytes else {
                    throw HomebrewRemoteOperationJournalError.unavailable
                }
                let presentation = try presentationEntry(for: envelope)
                try writePresentationMarker(.init(
                    journalDigest: Data(SHA256.hash(data: bytes)),
                    entry: presentation
                ))
                try presentationFault(.beforeJournalReplace)
                try atomicReplace(bytes)
                try presentationFault(.afterJournalReplace)
                try applyPresentationEntry(presentation)
                try presentationFault(.afterHistoryApply)
                try removePresentationMarker()
            } catch let error as HomebrewRemoteOperationJournalError {
                throw error
            } catch {
                throw HomebrewRemoteOperationJournalError.unavailable
            }
        }
    }

    package func presentationHistory() throws -> [OperationPresentationEntry] {
        try lock.withLock { try verifyDirectory(); try recoverPresentationHistory(); return try readPresentationHistory() }
    }

    private func presentationEntry(for envelope: JournalEnvelopeV1) throws -> OperationPresentationEntry {
        let record = try decodeOperationJournalRecordV1(envelope.record)
        let offer = try decodeOperationOfferV1(envelope.offer)
        let terminal = record.phase == "terminal"
        let state = terminal ? (record.terminalDisposition == "completed" ? "succeeded" : "failed") : (record.phase == "received" || record.phase == "preflight-accepted" ? "offered" : "running")
        let existing = try readPresentationHistory().last { $0.finishedAt == nil && $0.operation == offer.operation.rawValue && $0.targetKind == offer.target.kind.rawValue && $0.targetIdentity == offer.target.identity }
        return .init(presentationID: existing?.presentationID ?? UUID(), operation: offer.operation.rawValue, targetKind: offer.target.kind.rawValue, targetIdentity: offer.target.identity, state: state, finishedAt: terminal ? record.updatedAt : nil)
    }

    private func recoverPresentationHistory() throws {
        guard let marker = try readPresentationMarker() else { return }
        guard let canonical = try readFileIfPresent() else { try removePresentationMarker(); return }
        if Data(SHA256.hash(data: canonical)) == marker.journalDigest {
            try applyPresentationEntry(marker.entry)
        }
        try removePresentationMarker()
    }

    private func applyPresentationEntry(_ entry: OperationPresentationEntry) throws {
        var entries = try readPresentationHistory()
        entries.removeAll { $0.presentationID == entry.presentationID }
        entries.append(entry)
        try writePrivateJSON(Array(entries.suffix(Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount))), named: presentationHistoryName)
    }
    private func readPresentationHistory() throws -> [OperationPresentationEntry] {
        guard let data = try readPrivateFile(named: presentationHistoryName) else { return [] }
        return try JSONDecoder().decode([OperationPresentationEntry].self, from: data)
    }
    private func readPresentationMarker() throws -> OperationPresentationMarker? {
        guard let data = try readPrivateFile(named: presentationMarkerName) else { return nil }
        return try JSONDecoder().decode(OperationPresentationMarker.self, from: data)
    }
    private func writePresentationMarker(_ marker: OperationPresentationMarker) throws { try writePrivateJSON(marker, named: presentationMarkerName) }
    private func removePresentationMarker() throws {
        let path = directory.appending(path: presentationMarkerName).path
        var status = stat()
        if lstat(path, &status) == 0 {
            guard (status.st_mode & S_IFMT) == S_IFREG, status.st_uid == ownerUID,
                  status.st_nlink == 1, (status.st_mode & 0o7777) == (S_IRUSR | S_IWUSR),
                  unlink(path) == 0
            else { throw HomebrewRemoteOperationJournalError.unavailable }
        } else if errno != ENOENT { throw HomebrewRemoteOperationJournalError.unavailable }
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw HomebrewRemoteOperationJournalError.unavailable }
        defer { _ = close(descriptor) }
        guard fsync(descriptor) == 0 else { throw HomebrewRemoteOperationJournalError.unavailable }
    }
    private func readPrivateFile(named name: String) throws -> Data? {
        let path = directory.appending(path: name).path
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        if descriptor < 0 { guard errno == ENOENT else { throw HomebrewRemoteOperationJournalError.unavailable }; return nil }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == ownerUID, status.st_nlink == 1,
              (status.st_mode & 0o7777) == (S_IRUSR | S_IWUSR), status.st_size >= 0,
              UInt64(status.st_size) <= JournalEnvelopeV1.maximumEncodedBytes
        else { throw HomebrewRemoteOperationJournalError.unavailable }
        var data = Data(count: Int(status.st_size))
        var offset = 0
        try data.withUnsafeMutableBytes { buffer in
            while offset < buffer.count {
                let count = Darwin.read(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw HomebrewRemoteOperationJournalError.unavailable }
                offset += count
            }
        }
        return data
    }
    private func writePrivateJSON<T: Encodable>(_ value: T, named name: String) throws {
        let bytes = try JSONEncoder().encode(value)
        guard UInt64(bytes.count) <= JournalEnvelopeV1.maximumEncodedBytes else { throw HomebrewRemoteOperationJournalError.unavailable }
        try atomicReplace(bytes, named: name)
    }

    private func ensureDirectory() throws {
        var status = stat()
        if lstat(directory.path, &status) == 0 {
            try verifyDirectory(status)
            return
        }
        guard errno == ENOENT, mkdir(directory.path, S_IRWXU) == 0 else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
        try verifyDirectory()
    }

    private func verifyDirectory() throws {
        var status = stat()
        guard lstat(directory.path, &status) == 0 else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
        try verifyDirectory(status)
    }

    private func verifyDirectory(_ status: stat) throws {
        guard (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == ownerUID,
              (status.st_mode & 0o7777) == S_IRWXU
        else { throw HomebrewRemoteOperationJournalError.unavailable }
    }

    private func verifyFileIfPresent() throws -> Bool {
        var status = stat()
        if lstat(url.path, &status) != 0 {
            guard errno == ENOENT else { throw HomebrewRemoteOperationJournalError.unavailable }
            return false
        }
        guard (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == ownerUID,
              status.st_nlink == 1,
              (status.st_mode & 0o7777) == (S_IRUSR | S_IWUSR)
        else { throw HomebrewRemoteOperationJournalError.unavailable }
        return true
    }

    private func readFileIfPresent() throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        if descriptor < 0 {
            guard errno == ENOENT else {
                throw HomebrewRemoteOperationJournalError.unavailable
            }
            return nil
        }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == ownerUID,
              status.st_nlink == 1,
              (status.st_mode & 0o7777) == (S_IRUSR | S_IWUSR),
              status.st_size >= 0,
              UInt64(status.st_size) <= JournalEnvelopeV1.maximumEncodedBytes
        else { throw HomebrewRemoteOperationJournalError.unavailable }
        var bytes = Data(count: Int(status.st_size))
        var offset = 0
        try bytes.withUnsafeMutableBytes { buffer in
            while offset < buffer.count {
                let count = Darwin.read(
                    descriptor,
                    buffer.baseAddress!.advanced(by: offset),
                    buffer.count - offset
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw HomebrewRemoteOperationJournalError.unavailable
                }
                offset += count
            }
        }
        var trailing: UInt8 = 0
        let trailingCount = Darwin.read(descriptor, &trailing, 1)
        guard trailingCount == 0 else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
        return bytes
    }

    func clearFileUnderLock(_ predicate: (JournalEnvelopeV1) throws -> Bool) throws {
        try lock.withLock {
            try verifyDirectory()
            try recoverPresentationHistory()
            guard let bytes = try readFileIfPresent() else { return }
            try JournalEnvelopeV1.validateOuterJSON(bytes)
            let envelope = try JSONDecoder().decode(JournalEnvelopeV1.self, from: bytes)
            try envelope.validate()
            guard try predicate(envelope) else { throw HomebrewRemoteOperationJournalError.conflict }
            if unlink(url.path) != 0, errno != ENOENT {
                throw HomebrewRemoteOperationJournalError.unavailable
            }
            let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard dirFD >= 0 else { throw HomebrewRemoteOperationJournalError.unavailable }
            defer { _ = close(dirFD) }
            guard fsync(dirFD) == 0 else { throw HomebrewRemoteOperationJournalError.unavailable }
        }
    }

    private func atomicReplace(_ bytes: Data, named name: String = "homebrew-remote-operation.v1") throws {
        let destination = directory.appending(path: name)
        let temporary = directory.appending(path: ".\(name).\(UUID().uuidString).tmp")
        let fileDescriptor = open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard fileDescriptor >= 0 else { throw HomebrewRemoteOperationJournalError.unavailable }
        var renamed = false
        var descriptorOpen = true
        defer {
            if descriptorOpen { _ = close(fileDescriptor) }
            if !renamed { _ = unlink(temporary.path) }
        }
        guard fchmod(fileDescriptor, S_IRUSR | S_IWUSR) == 0 else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
        try writeAll(bytes, to: fileDescriptor)
        guard fsync(fileDescriptor) == 0 else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
        let closeResult = close(fileDescriptor)
        descriptorOpen = false
        guard closeResult == 0 else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
        guard rename(temporary.path, destination.path) == 0 else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
        renamed = true
        let directoryDescriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directoryDescriptor >= 0 else { throw HomebrewRemoteOperationJournalError.unavailable }
        defer { _ = close(directoryDescriptor) }
        guard fsync(directoryDescriptor) == 0 else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
    }

    private func writeAll(_ bytes: Data, to descriptor: Int32) throws {
        try bytes.withUnsafeBytes { rawBuffer in
            guard var base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            while remaining > 0 {
                let written = Darwin.write(descriptor, base, remaining)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw HomebrewRemoteOperationJournalError.unavailable }
                remaining -= written
                base = base.advanced(by: written)
            }
        }
    }
}

package struct OperationPresentationEntry: Codable, Equatable, Sendable {
    package let presentationID: UUID
    package let operation: String
    package let targetKind: String
    package let targetIdentity: String
    package let state: String
    package let finishedAt: UInt64?
}

private struct OperationPresentationMarker: Codable {
    let journalDigest: Data
    let entry: OperationPresentationEntry
}

package final class HomebrewRemoteOperationJournalCommitter:
  HomebrewContainmentRemoteExecutionCommitting, @unchecked Sendable
{
    let journal: DarwinHomebrewRemoteOperationJournal
    private let client: HomebrewRemoteOperationClient
    private let now: @Sendable () -> UInt64
  package init(
    journal: DarwinHomebrewRemoteOperationJournal, client: HomebrewRemoteOperationClient,
    now: @escaping @Sendable () -> UInt64
  ) {
    self.journal = journal
    self.client = client
    self.now = now
  }

    // An offer becomes local execution authority only after this complete envelope is
    // durable. A newer offer cannot replace an unresolved record; a matching replay
    // keeps the exact prior evidence, and a different offer may replace only a
    // terminal record.
    package func persistReceivedOffer(
        _ offer: OperationOfferV1
    ) throws -> HomebrewContainmentRemoteOperation {
        let operation = try remoteOperation(from: offer)
        let offerBytes = try canonicalOfferBytes(offer)
        if let existing = try journal.read() {
            let prior = try decodeOperationJournalRecordV1(existing.record)
            let priorOffer = try decodeOperationOfferV1(existing.offer)
            guard prior.operationId == priorOffer.operationId,
                  prior.deliveryAttemptId == priorOffer.deliveryAttemptId,
                  prior.offerDigest == priorOffer.offerDigest
            else { throw HomebrewRemoteOperationJournalError.corrupt }
            let givenUp = journal.refusals.isGivenUp(prior.deliveryAttemptId)
            if priorOffer == offer {
                // A given-up attempt that never ran is not run now.
                guard !givenUp || prior.phase == "terminal" else {
                    throw HomebrewRemoteOperationJournalError.conflict
                }
                return operation
            }
            guard prior.phase == "terminal" || givenUp else {
                throw HomebrewRemoteOperationJournalError.conflict
            }
        }
        let record = try makeRecord(
            offer, phase: "received", pre: nil, start: nil, report: nil,
            result: nil, disposition: nil, reason: nil
        )
        try journal.write(try JournalEnvelopeV1(record: record, offer: offerBytes))
        return operation
    }

    // Reading the journal is deliberately also strict offer reconstruction. It is
    // never a source of new authority: the envelope's integrity and protocol
    // decoder have already bound every coordinate before this returns.
    package func validateRecoveryCompatibility() throws {
        _ = try journal.read()
    }

    package func recoverOperation() throws -> HomebrewContainmentRemoteOperation? {
        guard let envelope = try journal.read() else { return nil }
        let record = try decodeOperationJournalRecordV1(envelope.record)
        let offer = try decodeOperationOfferV1(envelope.offer)
        guard record.operationId == offer.operationId,
              record.deliveryAttemptId == offer.deliveryAttemptId,
              record.offerDigest == offer.offerDigest,
              record.targetBinding == offer.targetBinding,
              record.policyIdentity == offer.policyIdentity
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        if record.phase == "terminal",
      ["prelaunch-failed", "post-start-failed"].contains(record.terminalDisposition ?? "")
    {
            return nil
        }
        // The containment latch is flushed and cleared through recovery, so a report
        // or result still pending keeps the operation even when it was given up.
        if !["report-pending", "result-pending"].contains(record.terminalDisposition ?? ""),
           journal.refusals.isGivenUp(record.deliveryAttemptId) {
            return nil
        }
        return try remoteOperation(from: offer)
    }

  package func journalAuthority(for operationID: UUID) async throws
    -> HomebrewContainmentRemoteJournalAuthority
  {
    guard let envelope = try journal.read() else {
      throw HomebrewRemoteOperationJournalError.unavailable
    }
        let record = try decodeOperationJournalRecordV1(envelope.record)
        guard record.operationId == operationID.uuidString.lowercased(),
              let phase = phase(record.phase),
              let deliveryAttemptID = UUID(uuidString: record.deliveryAttemptId)
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        return HomebrewContainmentRemoteJournalAuthority(
            operationID: operationID, deliveryAttemptID: deliveryAttemptID,
            canonicalOfferDigest: try digestData(record.offerDigest), phase: phase,
            hasPendingStart: phase == .preflightAccepted && envelope.startRequest != nil
        )
    }
  package func recoverPendingReport(
    executionID: UUID, report: HomebrewContainmentReportV1, canonicalDigest: Data
  ) async throws -> HomebrewContainmentRemotePendingReportRecovery {
        guard let envelope = try journal.read() else { return .unavailableOrCorrupt }
        guard let stored = envelope.report else { throw HomebrewRemoteOperationJournalError.corrupt }
        let record = try decodeOperationJournalRecordV1(envelope.record)
        let reportBytes = try canonicalReportBytes(report)
        let computedDigest = try canonicalHomebrewContainmentReportDigest(report)
        guard canonicalDigest == computedDigest,
              record.operationId == executionID.uuidString.lowercased(), stored == reportBytes,
      record.containmentReportDigest
        == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(canonicalDigest)
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        return .remoteDecisionDurablyCommittedOrReplayed
    }
    package func recoverStartAccepted(
        for operationID: UUID
    ) async throws -> HomebrewContainmentRemoteRecoveryContext {
        let envelope = try require(operationID.uuidString.lowercased())
        let record = try decodeOperationJournalRecordV1(envelope.record)
        guard record.phase == "start-accepted", record.terminalDisposition == nil,
              let bytes = envelope.recoveryContext
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        let context = try HomebrewContainmentRemoteRecoveryContext(canonicalBytes: bytes)
        guard let preStateDigest = record.preStateDigest else {
            throw HomebrewRemoteOperationJournalError.corrupt
        }
    let decodedPreStateDigest =
      try DeviceAuthenticationProtocolV2
            .decodeCanonicalBase64URL(
                preStateDigest,
                expectedByteCount: Int(CommandLimitsV1.digestBytes)
            )
        guard context.preStateDigest == decodedPreStateDigest
        else {
            throw HomebrewRemoteOperationJournalError.corrupt
        }
        return context
    }
    package func recoverInterruptedOutputCapture() async throws -> HomebrewOperationOutputCapture? {
        guard let envelope = try journal.read() else {
            throw HomebrewRemoteOperationJournalError.unavailable
        }
        let record = try decodeOperationJournalRecordV1(envelope.record)
        let interruptedBeforeReport = record.phase == "start-accepted"
        let interruptedAfterReport =
            record.phase == "terminal" && record.terminalDisposition == "report-pending"
        guard interruptedBeforeReport || interruptedAfterReport,
              record.outputCaptureStarted,
              envelope.outputManifest == nil,
              envelope.outputChunk == nil,
              envelope.outputChunkReceipt == nil
        else { return nil }
        // The launch was already authorized, but its process is no longer
        // observable. Never relaunch it; report only the durable empty safe
        // prefix as truncated.
        return HomebrewOperationOutputCapture(
            summary: OperationOutputSummaryV1(
                stdoutCategories: [], stderrCategories: [], termination: "io-failed"
            ),
            truncated: true,
            succeeded: false
        )
    }
    package func acceptStart(_ context: HomebrewContainmentRemoteStartContext) async throws {
        var envelope = try require(context)
        let offer = try decodeOperationOfferV1(envelope.offer)
        guard offer.deliveryAttemptId == context.deliveryAttemptID.uuidString.lowercased(),
              try digestData(offer.offerDigest) == context.canonicalOfferDigest,
              offer.operation == protocolOperation(context.operation),
              offer.target == context.target,
      offer.policyIdentity
        == PolicyIdentityV1(
                effectiveRevision: context.policyIdentity.effectiveRevision,
                authenticatedEnvelopeDigest:
                    context.policyIdentity.authenticatedEnvelopeDigest
              )
        else { throw HomebrewRemoteOperationJournalError.conflict }
        var prior = try decodeOperationJournalRecordV1(envelope.record)
        guard prior.phase == "received" || prior.phase == "preflight-accepted",
      prior.terminalDisposition == nil
    else {
            throw HomebrewRemoteOperationJournalError.conflict
        }
        let preStateDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            context.preStateDigest
        )
        guard let recoveryContext = context.recoveryContext,
              recoveryContext.preStateDigest == context.preStateDigest,
              recoveryContext.plan.operation == offer.operation,
              recoveryContext.plan.target == offer.target
        else { throw HomebrewRemoteOperationJournalError.conflict }
        let recoveryBytes = try recoveryContext.canonicalBytes()
        if prior.phase == "received" {
      let pre = try makeRecord(
        offer, phase: "preflight-accepted", pre: context.preStateDigest, start: nil, report: nil,
        result: nil, disposition: nil, reason: nil)
            let digest = try recordDigest(pre)
            let requestBytes = try canonicalOperationBytes(
                OperationAcknowledgementRequestV1(
                    operationId: offer.operationId,
                    deliveryAttemptId: offer.deliveryAttemptId,
                    offerDigest: offer.offerDigest,
                    journalDigest: digest,
                    acknowledgedAt: now()
                )
            )
            envelope = try JournalEnvelopeV1(
                record: pre, offer: envelope.offer, preflightRecord: pre,
                acknowledgementRequest: requestBytes,
                recoveryContext: recoveryBytes
            )
            try journal.write(envelope)
            prior = try decodeOperationJournalRecordV1(pre)
        }
        guard prior.preStateDigest == preStateDigest,
              let preflightRecord = envelope.preflightRecord,
              let acknowledgementRequest = envelope.acknowledgementRequest,
              envelope.recoveryContext == recoveryBytes
        else { throw HomebrewRemoteOperationJournalError.conflict }
        if envelope.startRequest == nil {
            let acknowledgement = try await reporting(offer.deliveryAttemptId) {
                try await client.acknowledge(requestBytes: acknowledgementRequest)
            }
            let acknowledgementBytes = try canonicalOperationBytes(acknowledgement)
            let startRequestBytes = try canonicalOperationBytes(OperationStartRequestV1(
                operationId: offer.operationId,
                deliveryAttemptId: offer.deliveryAttemptId,
                offerDigest: offer.offerDigest,
                journalDigest: try recordDigest(preflightRecord),
                policyIdentity: offer.policyIdentity,
                preStateDigest: preStateDigest,
                requestedAt: now()
            ))
            envelope = try JournalEnvelopeV1(
                record: envelope.record, offer: envelope.offer,
                preflightRecord: preflightRecord,
                acknowledgementRequest: acknowledgementRequest,
                acknowledgementReceipt: acknowledgementBytes,
                startRequest: startRequestBytes,
                recoveryContext: recoveryBytes
            )
            try journal.write(envelope)
        }
        try await commitStartReceipt(envelope, offer: offer)
    }

    package func replayExpiredStart(for operation: HomebrewContainmentRemoteOperation) async throws -> Bool {
        let envelope = try require(operation.operationID.uuidString.lowercased())
        let offer = try decodeOperationOfferV1(envelope.offer)
        guard try remoteOperation(from: offer) == operation else {
            throw HomebrewRemoteOperationJournalError.conflict
        }
        let record = try decodeOperationJournalRecordV1(envelope.record)
        guard offer.leaseExpiresAt <= now(), record.phase == "preflight-accepted",
              envelope.startRequest != nil
        else { return false }
        // A replay can resolve a lost response, not give a new invocation launch authority.
        try await commitStartReceipt(envelope, offer: offer)
        return true
    }

    private func commitStartReceipt(_ envelope: JournalEnvelopeV1, offer: OperationOfferV1) async throws {
        let record = try decodeOperationJournalRecordV1(envelope.record)
        let preStateDigest = try digestData(try required(record.preStateDigest))
        let startRequest = try required(envelope.startRequest)
        let receipt = try await reporting(offer.deliveryAttemptId) {
            try await client.start(requestBytes: startRequest)
        }
        let started = try makeRecord(
            offer, phase: "start-accepted", pre: preStateDigest,
            start: try hashOperationV1(.startReceipt(receipt)), report: nil, result: nil,
            disposition: nil, reason: nil
        )
        try journal.write(try JournalEnvelopeV1(
            record: started, offer: envelope.offer, preflightRecord: envelope.preflightRecord,
            acknowledgementRequest: envelope.acknowledgementRequest,
            acknowledgementReceipt: envelope.acknowledgementReceipt,
            startRequest: startRequest, startReceipt: try canonicalOperationBytes(receipt),
            recoveryContext: envelope.recoveryContext
        ))
    }

  package func beginOutputCapture() async throws {
    let envelope = try requireActiveStart()
    let prior = try decodeOperationJournalRecordV1(envelope.record)
    if prior.outputCaptureStarted { return }
    let offer = try decodeOperationOfferV1(envelope.offer)
    let record = try makeRecord(
      offer, phase: "start-accepted", pre: try digestData(try required(prior.preStateDigest)),
      start: try hashOperationV1(
        .startReceipt(try decodeOperationStartReceiptV1(try required(envelope.startReceipt)))),
      report: nil, result: nil, disposition: nil, reason: nil, outputCaptureStarted: true
    )
    try journal.write(
      try JournalEnvelopeV1(
        record: record, offer: envelope.offer, preflightRecord: envelope.preflightRecord,
        acknowledgementRequest: envelope.acknowledgementRequest,
        acknowledgementReceipt: envelope.acknowledgementReceipt,
        startRequest: envelope.startRequest, startReceipt: envelope.startReceipt,
        recoveryContext: envelope.recoveryContext
      ))
  }
  package func persistPrelaunchFailure(_ context: HomebrewContainmentRemotePrelaunchFailureContext)
    async throws
  {
    try terminalFailure(
      context.operationID, context.deliveryAttemptID, context.canonicalOfferDigest,
      reason: failure(context.failure), postStart: false)
  }
  package func persistTerminalDecision(_ decision: HomebrewContainmentRemoteTerminalDecision)
    async throws
  {
    switch decision {
    case .failure(let value):
      try terminalFailure(
        value.operationID, value.deliveryAttemptID, value.canonicalOfferDigest,
        reason: failure(value.failure), postStart: true)
    case .pendingUpgradeStartInvalidated(let operation):
      try terminalFailure(
        operation.operationID, operation.deliveryAttemptID, operation.canonicalOfferDigest,
        reason: failure(HomebrewContainmentRemotePrelaunchFailure.targetAuthorityChanged),
        postStart: false, invalidatesPendingUpgradeStart: true)
        case .report(let report, let canonicalDigest):
      let envelope = try require(report.executionId)
      let offer = try decodeOperationOfferV1(envelope.offer)
            let prior = try decodeOperationJournalRecordV1(envelope.record)
            let reportBytes = try canonicalReportBytes(report)
            guard canonicalDigest == (try canonicalHomebrewContainmentReportDigest(report)) else {
                throw HomebrewRemoteOperationJournalError.corrupt
            }
            if prior.phase == "terminal" {
        guard
          ["report-pending", "result-pending", "completed"].contains(
                    prior.terminalDisposition ?? ""
                ), envelope.report == reportBytes,
                   prior.containmentReportDigest
                    == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(canonicalDigest)
                else { throw HomebrewRemoteOperationJournalError.conflict }
                return
            }
            let noStartReport = isNoStartReportOutcome(report.outcome)
            let isStarted = prior.phase == "start-accepted"
            guard prior.terminalDisposition == nil,
                  isStarted || (prior.phase == "received" && noStartReport)
            else { throw HomebrewRemoteOperationJournalError.conflict }
      let pre =
        isStarted
                ? try prior.preStateDigest.map { try digestData($0) }
                : try digestData(report.preStateDigest)
            let start: Data?
            if isStarted, let bytes = envelope.startReceipt {
                start = try hashOperationV1(.startReceipt(try decodeOperationStartReceiptV1(bytes)))
      } else {
        start = nil
      }
      let record = try makeRecord(
        offer, phase: "terminal", pre: pre, start: start, report: canonicalDigest, result: nil,
        disposition: "report-pending", reason: nil,
        outputCaptureStarted: prior.outputCaptureStarted, nextOutputOrdinal: prior.nextOutputOrdinal
      )
      try journal.write(
        try JournalEnvelopeV1(
          record: record, offer: envelope.offer,
                preflightRecord: envelope.preflightRecord,
                acknowledgementRequest: envelope.acknowledgementRequest,
                acknowledgementReceipt: envelope.acknowledgementReceipt,
                startRequest: envelope.startRequest, startReceipt: envelope.startReceipt,
                recoveryContext: envelope.recoveryContext,
                report: reportBytes))
        }
    }
  package func persistReportDelivery(report: HomebrewContainmentReportV1, canonicalDigest: Data)
    async throws
  {
        let envelope = try require(report.executionId)
        let prior = try decodeOperationJournalRecordV1(envelope.record)
        let reportBytes = try canonicalReportBytes(report)
        guard envelope.report == reportBytes,
      prior.containmentReportDigest
        == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(canonicalDigest)
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        if let storedResult = envelope.result {
      guard
        prior.terminalDisposition == "result-pending" || prior.terminalDisposition == "completed"
      else { throw HomebrewRemoteOperationJournalError.corrupt }
            let value = try decodeOperationResultV1(storedResult)
            let offer = try decodeOperationOfferV1(envelope.offer)
            guard value.operationId == offer.operationId,
                  value.deliveryAttemptId == offer.deliveryAttemptId,
                  value.offerDigest == offer.offerDigest,
        value.containmentReportDigest
          == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(canonicalDigest),
                  value.postStateDigest == report.postStateDigest
            else { throw HomebrewRemoteOperationJournalError.corrupt }
            return
        }
        // With its output given up, a result could not name a delivered chunk.
        guard !journal.refusals.isGivenUp(prior.deliveryAttemptId) else { return }
        let offer = try decodeOperationOfferV1(envelope.offer)
    let manifest: OperationOutputManifestV1
    if let bytes = envelope.outputManifest {
      manifest = try decodeOperationOutputManifestV1(bytes)
      try JournalEnvelopeV1.requireDeliveredOutputReceipt(
        manifestBytes: bytes, chunkBytes: envelope.outputChunk,
        receiptBytes: envelope.outputChunkReceipt, journal: prior
      )
    } else {
      guard !prior.outputCaptureStarted else { throw HomebrewRemoteOperationJournalError.corrupt }
      manifest = OperationOutputManifestV1(
        disposition: "not-captured", chunkDigests: [],
        aggregateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
          Data(SHA256.hash(data: Data()))), redactedBytes: 0, truncated: false)
    }
    let value = OperationResultV1(
      operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId,
      offerDigest: offer.offerDigest, journalDigest: try recordDigest(envelope.record),
      postStateDigest: report.postStateDigest,
      containmentReportDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        canonicalDigest), outputManifest: manifest, completedAt: now())
        let resultBytes = try JSONEncoder().encode(value)
        let pre = try prior.preStateDigest.map { try digestData($0) }
        let start: Data?
    if let bytes = envelope.startReceipt {
      start = try hashOperationV1(.startReceipt(try decodeOperationStartReceiptV1(bytes)))
    } else {
      start = nil
    }
    let record = try makeRecord(
      offer, phase: "terminal", pre: pre, start: start, report: canonicalDigest,
      result: try hashOperationV1(.result(value)), disposition: "result-pending", reason: nil,
      outputCaptureStarted: prior.outputCaptureStarted, nextOutputOrdinal: prior.nextOutputOrdinal)
    try journal.write(
      try JournalEnvelopeV1(
        record: record, offer: envelope.offer,
            preflightRecord: envelope.preflightRecord,
            acknowledgementRequest: envelope.acknowledgementRequest,
            acknowledgementReceipt: envelope.acknowledgementReceipt,
            startRequest: envelope.startRequest, startReceipt: envelope.startReceipt,
            recoveryContext: envelope.recoveryContext,
        report: reportBytes, outputManifest: envelope.outputManifest,
        outputChunk: envelope.outputChunk, outputChunkReceipt: envelope.outputChunkReceipt,
        resultPriorRecord: envelope.record, result: resultBytes))
  }
  package func persistOutputCapture(_ capture: HomebrewOperationOutputCapture) async throws {
    let envelope = try requireActiveReport()
    let prior = try decodeOperationJournalRecordV1(envelope.record)
    guard prior.outputCaptureStarted else { throw HomebrewRemoteOperationJournalError.corrupt }
    let offer = try decodeOperationOfferV1(envelope.offer)
    let summaryBytes = try buildOperationOutputSummaryBytesV1(capture.summary)
    let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: summaryBytes)))
    let chunk = OperationOutputChunkV1(
      operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId,
      offerDigest: offer.offerDigest, ordinal: prior.nextOutputOrdinal,
      payloadDigest: digest,
      payload: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(summaryBytes)
    )
    let chunkBytes = try canonicalOperationBytes(chunk)
    _ = try decodeOperationOutputChunkV1(chunkBytes)
    let manifest = OperationOutputManifestV1(
      disposition: capture.truncated ? "truncated" : "captured",
      chunkDigests: [digest], aggregateDigest: digest,
      redactedBytes: UInt64(summaryBytes.count), truncated: capture.truncated
    )
    let manifestBytes = try canonicalOperationBytes(manifest)
    _ = try decodeOperationOutputManifestV1(manifestBytes)
    if let retainedManifest = envelope.outputManifest {
      guard retainedManifest == manifestBytes, envelope.outputChunk == chunkBytes else {
        throw HomebrewRemoteOperationJournalError.corrupt
      }
      return
    }
    let record = try makeRecord(
      offer, phase: "terminal", pre: try digestData(try required(prior.preStateDigest)),
      start: try hashOperationV1(
        .startReceipt(try decodeOperationStartReceiptV1(try required(envelope.startReceipt)))),
      report: try digestData(try required(prior.containmentReportDigest)), result: nil,
      disposition: "report-pending", reason: nil, outputCaptureStarted: true,
      nextOutputOrdinal: prior.nextOutputOrdinal
    )
    try journal.write(
      try JournalEnvelopeV1(
        record: record, offer: envelope.offer, preflightRecord: envelope.preflightRecord,
        acknowledgementRequest: envelope.acknowledgementRequest,
        acknowledgementReceipt: envelope.acknowledgementReceipt,
        startRequest: envelope.startRequest, startReceipt: envelope.startReceipt,
        recoveryContext: envelope.recoveryContext, report: envelope.report,
        outputManifest: manifestBytes, outputChunk: chunkBytes
      ))
  }
  package func deliverPendingOutput() async throws {
    guard let envelope = try journal.read(), let chunkBytes = envelope.outputChunk else { return }
    guard envelope.outputChunkReceipt == nil else { return }
    let prior = try decodeOperationJournalRecordV1(envelope.record)
    guard !journal.refusals.isGivenUp(prior.deliveryAttemptId) else { return }
    let chunk = try decodeOperationOutputChunkV1(chunkBytes)
    guard let receipt = try await report(chunk.deliveryAttemptId, {
      try await client.sendOutputChunk(chunkBytes: chunkBytes)
    }) else { return }
    guard receipt.ordinal == chunk.ordinal else {
      throw HomebrewRemoteOperationJournalError.corrupt
    }
    let offer = try decodeOperationOfferV1(envelope.offer)
    let record = try makeRecord(
      offer, phase: prior.phase, pre: try digestData(try required(prior.preStateDigest)),
      start: try hashOperationV1(
        .startReceipt(try decodeOperationStartReceiptV1(try required(envelope.startReceipt)))),
      report: try digestData(try required(prior.containmentReportDigest)),
      result: prior.resultDigest.flatMap { try? digestData($0) },
      disposition: prior.terminalDisposition, reason: prior.failureReason,
      outputCaptureStarted: true, nextOutputOrdinal: chunk.ordinal + 1
    )
    try journal.write(
      try JournalEnvelopeV1(
        record: record, offer: envelope.offer, preflightRecord: envelope.preflightRecord,
        acknowledgementRequest: envelope.acknowledgementRequest,
        acknowledgementReceipt: envelope.acknowledgementReceipt,
        startRequest: envelope.startRequest, startReceipt: envelope.startReceipt,
        recoveryContext: envelope.recoveryContext, report: envelope.report,
        outputManifest: envelope.outputManifest, outputChunk: chunkBytes,
        outputChunkReceipt: try canonicalOperationBytes(receipt),
        resultPriorRecord: envelope.resultPriorRecord, result: envelope.result,
        resultReceipt: envelope.resultReceipt
      ))
    }
    package func deliverPendingResult() async throws {
        guard let envelope = try journal.read(), let resultBytes = envelope.result else { return }
        let prior = try decodeOperationJournalRecordV1(envelope.record)
        guard prior.phase == "terminal", prior.terminalDisposition == "result-pending",
              !journal.refusals.isGivenUp(prior.deliveryAttemptId)
        else { return }
        let value = try decodeOperationResultV1(resultBytes)
        if value.outputManifest.disposition != "not-captured" {
          guard let manifestBytes = envelope.outputManifest else {
            throw HomebrewRemoteOperationJournalError.corrupt
          }
          try JournalEnvelopeV1.requireDeliveredOutputReceipt(
            manifestBytes: manifestBytes, chunkBytes: envelope.outputChunk,
            receiptBytes: envelope.outputChunkReceipt, journal: prior
          )
        }
        guard let receipt = try await report(value.deliveryAttemptId, {
            try await client.sendResult(resultBytes: resultBytes)
        }) else { return }
        let offer = try decodeOperationOfferV1(envelope.offer)
        let pre = try prior.preStateDigest.map { try digestData($0) }
        let start: Data?
    if let bytes = envelope.startReceipt {
      start = try hashOperationV1(.startReceipt(try decodeOperationStartReceiptV1(bytes)))
    } else {
      start = nil
    }
    let record = try makeRecord(
      offer, phase: "terminal", pre: pre, start: start,
      report: try digestData(value.containmentReportDigest),
      result: try hashOperationV1(.result(value)), disposition: "completed", reason: nil,
      outputCaptureStarted: prior.outputCaptureStarted, nextOutputOrdinal: prior.nextOutputOrdinal)
        let receiptBytes = try canonicalOperationBytes(receipt)
    try journal.write(
      try JournalEnvelopeV1(
        record: record, offer: envelope.offer,
            preflightRecord: envelope.preflightRecord,
            acknowledgementRequest: envelope.acknowledgementRequest,
            acknowledgementReceipt: envelope.acknowledgementReceipt,
            startRequest: envelope.startRequest, startReceipt: envelope.startReceipt,
            recoveryContext: envelope.recoveryContext,
        report: envelope.report, outputManifest: envelope.outputManifest,
        outputChunk: envelope.outputChunk, outputChunkReceipt: envelope.outputChunkReceipt,
        resultPriorRecord: envelope.resultPriorRecord,
            result: resultBytes, resultReceipt: receiptBytes))
    }
    package func deliverPendingFailure() async throws {
    guard let envelope = try journal.read(), let requestBytes = envelope.failureRequest else {
      return
    }
        let record = try decodeOperationJournalRecordV1(envelope.record)
        guard record.phase == "terminal",
              ["prelaunch-failed", "post-start-failed"].contains(
                record.terminalDisposition ?? ""
              )
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        // An invalidated pending start retains its request as evidence, but the
        // terminal decision is local to the journal, not a report under a new binding.
        guard !(record.terminalDisposition == "prelaunch-failed"
                && record.failureReason == "target-authority-changed"
                && envelope.startRequest != nil),
              envelope.failureReceipt == nil,
              !journal.refusals.isGivenUp(record.deliveryAttemptId)
        else { return }
        guard let receipt = try await report(record.deliveryAttemptId, {
            try await client.sendFailure(requestBytes: requestBytes)
        }) else { return }
        let receiptBytes = try canonicalOperationBytes(receipt)
    try journal.write(
      try JournalEnvelopeV1(
            record: envelope.record, offer: envelope.offer,
            preflightRecord: envelope.preflightRecord,
            acknowledgementRequest: envelope.acknowledgementRequest,
            acknowledgementReceipt: envelope.acknowledgementReceipt,
            startRequest: envelope.startRequest, startReceipt: envelope.startReceipt,
            recoveryContext: envelope.recoveryContext, report: envelope.report,
        outputManifest: envelope.outputManifest, outputChunk: envelope.outputChunk,
        outputChunkReceipt: envelope.outputChunkReceipt,
            resultPriorRecord: envelope.resultPriorRecord, result: envelope.result,
            resultReceipt: envelope.resultReceipt, failureRequest: requestBytes,
            failureReceipt: receiptBytes
        ))
    }
    /// Sends one report. Returns nil when the server's refusals have now given the
    /// attempt up, and throws while the report is still to be sent again.
    private func report<T>(_ attempt: String, _ send: () async throws -> T) async throws -> T? {
        do {
            let value = try await send()
            journal.refusals.delivered()
            return value
        } catch let error as HomebrewRemoteOperationClientError
            where error == .refused || error == .unauthorized {
            guard journal.refusals.refused(attempt, at: now()) else { throw error }
            // A 401 gives nothing up while the server refuses new sessions.
            if error == .unauthorized { try await client.confirmSession() }
            journal.refusals.giveUp(attempt)
            return nil
        }
    }

    /// As report, for a step that must not go on once the attempt is given up.
    private func reporting<T>(_ attempt: String, _ send: () async throws -> T) async throws -> T {
        guard let value = try await report(attempt, send) else {
            throw HomebrewRemoteOperationClientError.refused
        }
        return value
    }

  private func required<T>(_ value: T?) throws -> T {
    guard let value else { throw HomebrewRemoteOperationJournalError.corrupt }
    return value
  }
  private func requireActiveStart() throws -> JournalEnvelopeV1 {
    guard let envelope = try journal.read(),
      (try decodeOperationJournalRecordV1(envelope.record)).phase == "start-accepted"
    else { throw HomebrewRemoteOperationJournalError.corrupt }
    return envelope
  }
  private func requireActiveReport() throws -> JournalEnvelopeV1 {
    guard let envelope = try journal.read() else {
      throw HomebrewRemoteOperationJournalError.corrupt
    }
    let record = try decodeOperationJournalRecordV1(envelope.record)
    guard record.phase == "terminal", record.terminalDisposition == "report-pending",
      envelope.report != nil
    else { throw HomebrewRemoteOperationJournalError.corrupt }
    return envelope
  }
  private func require(_ context: HomebrewContainmentRemoteStartContext) throws -> JournalEnvelopeV1
  { try require(context.operationID.uuidString.lowercased()) }
  private func require(_ id: String) throws -> JournalEnvelopeV1 {
    guard let e = try journal.read(),
      (try decodeOperationJournalRecordV1(e.record)).operationId == id
    else { throw HomebrewRemoteOperationJournalError.conflict }
    return e
  }
  private func terminalFailure(
    _ id: UUID, _ attempt: UUID, _ digest: Data, reason: String, postStart: Bool,
    invalidatesPendingUpgradeStart: Bool = false
  ) throws {
        let envelope = try require(id.uuidString.lowercased())
        let offer = try decodeOperationOfferV1(envelope.offer)
        let prior = try decodeOperationJournalRecordV1(envelope.record)
        guard offer.deliveryAttemptId == attempt.uuidString.lowercased(),
              try digestData(offer.offerDigest) == digest
        else { throw HomebrewRemoteOperationJournalError.conflict }
        let pre: Data?
        let start: Data?
        if postStart {
            guard prior.phase == "start-accepted", let priorPre = prior.preStateDigest,
                  let receiptBytes = envelope.startReceipt
            else { throw HomebrewRemoteOperationJournalError.corrupt }
            pre = try digestData(priorPre)
            start = try hashOperationV1(.startReceipt(try decodeOperationStartReceiptV1(receiptBytes)))
        } else if invalidatesPendingUpgradeStart {
            guard offer.operation == .upgrade, prior.phase == "preflight-accepted",
                  envelope.startRequest != nil, let priorPre = prior.preStateDigest
            else { throw HomebrewRemoteOperationJournalError.conflict }
            pre = try digestData(priorPre)
            start = nil
        } else {
            guard prior.phase == "received" || prior.phase == "preflight-accepted" else {
                throw HomebrewRemoteOperationJournalError.conflict
            }
            pre = nil
            start = nil
        }
    let record = try makeRecord(
      offer, phase: "terminal", pre: pre, start: start, report: nil, result: nil,
      disposition: postStart ? "post-start-failed" : "prelaunch-failed", reason: reason,
      outputCaptureStarted: postStart && prior.outputCaptureStarted,
      nextOutputOrdinal: postStart ? prior.nextOutputOrdinal : 0)
        let failureRequest = try canonicalFailureRequestBytes(
            operationID: offer.operationId,
            deliveryAttemptID: offer.deliveryAttemptId,
            offerDigest: offer.offerDigest,
            journalDigest: try recordDigest(record),
            stage: postStart ? "post-start" : "prelaunch",
            reason: reason
        )
    try journal.write(
      try JournalEnvelopeV1(
        record: record, offer: envelope.offer,
            preflightRecord: envelope.preflightRecord,
            acknowledgementRequest: envelope.acknowledgementRequest,
            acknowledgementReceipt: envelope.acknowledgementReceipt,
            startRequest: envelope.startRequest,
            startReceipt: postStart ? envelope.startReceipt : nil,
            recoveryContext: (postStart || invalidatesPendingUpgradeStart) ? envelope.recoveryContext : nil,
            failureRequest: failureRequest))
    }
  private func makeRecord(
    _ o: OperationOfferV1, phase: String, pre: Data?, start: Data?, report: Data?, result: Data?,
    disposition: String?, reason: String?, outputCaptureStarted: Bool = false,
    nextOutputOrdinal: UInt64 = 0
  ) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let binding = try JSONSerialization.jsonObject(with: encoder.encode(o.targetBinding))
        let policy = try JSONSerialization.jsonObject(with: encoder.encode(o.policyIdentity))
        let null = NSNull()
    let object: [String: Any] = [
      "schemaId": "urn:brewmdm:protocol:operation-journal-record:v1", "protocolVersion": 1,
      "operationId": o.operationId, "deliveryAttemptId": o.deliveryAttemptId,
      "offerDigest": o.offerDigest, "targetBinding": binding, "phase": phase,
      "policyIdentity": policy,
      "preStateDigest": pre.map(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL) ?? null,
      "startReceiptDigest": start.map(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL)
        ?? null,
      "containmentReportDigest": report.map(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL)
        ?? null,
      "resultDigest": result.map(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL) ?? null,
      "terminalDisposition": disposition ?? null, "failureReason": reason ?? null,
      "outputCaptureStarted": outputCaptureStarted, "nextOutputOrdinal": nextOutputOrdinal,
      "updatedAt": now(),
    ]
    let d = try JSONSerialization.data(
      withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    _ = try decodeOperationJournalRecordV1(d)
    return d
  }
  private func recordDigest(_ d: Data) throws -> String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      try hashOperationV1(.journalRecord(try decodeOperationJournalRecordV1(d))))
    }
    private func canonicalReportBytes(_ report: HomebrewContainmentReportV1) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(report)
        guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        // The protocol requires the nullable field to be present. Synthesized
        // Codable otherwise omits a nil optional and would make a no-launch
        // denial report impossible to recover strictly.
        if report.postStateDigest == nil { object["postStateDigest"] = NSNull() }
        let bytes = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]
        )
        _ = try decodeHomebrewContainmentReportV1(bytes)
        return bytes
    }
    private func canonicalOperationBytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
    private func canonicalFailureRequestBytes(
        operationID: String, deliveryAttemptID: String, offerDigest: String,
        journalDigest: String, stage: String, reason: String
    ) throws -> Data {
        let object: [String: Any] = [
            "schemaId": OperationSchemaIDsV1.operation_failure_request,
            "protocolVersion": 1,
            "operationId": operationID,
            "deliveryAttemptId": deliveryAttemptID,
            "offerDigest": offerDigest,
            "journalDigest": journalDigest,
            "stage": stage,
            "failureReason": reason,
            "failedAt": now(),
        ]
        let bytes = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]
        )
        _ = try decodeOperationFailureRequestV1(bytes)
        return bytes
    }
    private func canonicalOfferBytes(_ offer: OperationOfferV1) throws -> Data {
        let bytes = try canonicalOperationBytes(offer)
        guard try decodeOperationOfferV1(bytes) == offer else {
            throw HomebrewRemoteOperationJournalError.corrupt
        }
        return bytes
    }
    private func remoteOperation(
        from offer: OperationOfferV1
    ) throws -> HomebrewContainmentRemoteOperation {
        guard let operationID = UUID(uuidString: offer.operationId),
              operationID.uuidString.lowercased() == offer.operationId,
              let deliveryAttemptID = UUID(uuidString: offer.deliveryAttemptId),
              deliveryAttemptID.uuidString.lowercased() == offer.deliveryAttemptId
        else { throw HomebrewRemoteOperationJournalError.corrupt }
        let operation: HomebrewContainmentOperation
        switch offer.operation {
        case .install: operation = .install
        case .upgrade: operation = .upgrade
        case .uninstall: operation = .uninstall
        case .tapAdd:
            throw HomebrewRemoteOperationJournalError.corrupt
        }
        return HomebrewContainmentRemoteOperation(
            operationID: operationID,
            deliveryAttemptID: deliveryAttemptID,
            canonicalOfferDigest: try digestData(offer.offerDigest),
            operation: operation,
            target: offer.target,
            caskUpgradePolicy: offer.caskUpgradePolicy,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: offer.targetBinding.endpointId,
                deviceKeyID: offer.targetBinding.deviceKeyId,
                deviceKeyFingerprint: offer.targetBinding.deviceKeyFingerprint,
                authorityVersion: offer.targetBinding.authorityVersion
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(
                effectiveRevision: offer.policyIdentity.effectiveRevision,
                authenticatedEnvelopeDigest: offer.policyIdentity.authenticatedEnvelopeDigest
            ),
            leaseExpiresAt: offer.leaseExpiresAt
        )
    }
  private func digestData(_ s: String) throws -> Data {
    try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(s, expectedByteCount: 32)
  }
  private func phase(_ s: String) -> HomebrewContainmentRemoteJournalPhase? {
    [
      "received": .received, "preflight-accepted": .preflightAccepted,
      "start-accepted": .startAccepted, "terminal": .terminal,
    ][s]
  }
    private func protocolOperation(
        _ operation: HomebrewContainmentOperation
    ) -> HomebrewPolicyOperationV1 {
        switch operation {
        case .install: .install
        case .uninstall: .uninstall
        case .upgrade: .upgrade
        }
    }
  private func failure(_ x: HomebrewContainmentRemotePrelaunchFailure) -> String {
    switch x {
    case .targetAuthorityChanged: "target-authority-changed"
    case .policyRefreshUnavailable: "policy-refresh-unavailable"
    case .policyChanged, .policyUnavailableOrChanged: "policy-changed"
    case .authoritativeStateUnavailable: "authoritative-state-unavailable"
    case .mirrorAdmissionRefused: "mirror-admission-refused"
    case .mirrorAdmissionUnavailable: "mirror-admission-unavailable"
    }
  }
  private func failure(_ x: HomebrewContainmentRemoteTerminalFailure) -> String {
    switch x {
    case .targetAuthorityChanged: "target-authority-changed"
    case .authoritativeStateUnavailable: "authoritative-state-unavailable"
    case .policyUnavailableOrChanged: "policy-changed"
    case .reportConstructionOrReservationUnavailable:
      "report-construction-or-reservation-unavailable"
    }
  }
    private func isNoStartReportOutcome(_ outcome: HomebrewContainmentOutcomeV1) -> Bool {
        switch outcome {
        case .policyUnavailableOrCorrupt, .targetDenied, .predictionUnavailableOrAmbiguous,
             .predictedMemberDenied, .preStateChanged:
            return true
        default:
            return false
        }
    }
}
