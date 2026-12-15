import BrewMDMProtocol
import Foundation

extension DarwinHomebrewRemoteOperationJournal {
    /// Removes an unstarted `"received"` offer record only when its offer identity matches
    /// and no preflight, acknowledgement, start, output, report, result, or failure exists.
    package func clearIfUnstartedReceived(
        operationID: UUID,
        deliveryAttemptID: UUID,
        canonicalOfferDigest: Data
    ) throws {
        let expectedOperationID = operationID.uuidString.lowercased()
        let expectedAttemptID = deliveryAttemptID.uuidString.lowercased()
        let expectedDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            canonicalOfferDigest
        )
        try clearFileUnderLock { envelope in
            let record = try decodeOperationJournalRecordV1(envelope.record)
            return record.operationId == expectedOperationID
                && record.deliveryAttemptId == expectedAttemptID
                && record.offerDigest == expectedDigest
                && record.phase == "received"
                && record.terminalDisposition == nil
                && envelope.preflightRecord == nil
                && envelope.acknowledgementRequest == nil
                && envelope.acknowledgementReceipt == nil
                && envelope.startRequest == nil
                && envelope.startReceipt == nil
                && envelope.recoveryContext == nil
                && envelope.report == nil
                && envelope.outputManifest == nil
                && envelope.outputChunk == nil
                && envelope.outputChunkReceipt == nil
                && envelope.resultPriorRecord == nil
                && envelope.result == nil
                && envelope.resultReceipt == nil
                && envelope.failureRequest == nil
                && envelope.failureReceipt == nil
        }
    }
}

extension HomebrewRemoteOperationJournalCommitter {
    package func acceptedStartTimestamp(for operationID: UUID) async -> UInt64? {
        guard let envelope = try? journal.read(),
              let record = try? decodeOperationJournalRecordV1(envelope.record),
              record.operationId == operationID.uuidString.lowercased(),
              let startReceiptBytes = envelope.startReceipt,
              let receipt = try? decodeOperationStartReceiptV1(startReceiptBytes)
        else {
            return nil
        }
        return receipt.acceptedAt
    }

    package func discardExpiredUnstartedOffer(
        operationID: UUID,
        deliveryAttemptID: UUID,
        canonicalOfferDigest: Data
    ) async throws {
        try journal.clearIfUnstartedReceived(
            operationID: operationID,
            deliveryAttemptID: deliveryAttemptID,
            canonicalOfferDigest: canonicalOfferDigest
        )
    }
}
