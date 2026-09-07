import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("remote operation journal")
struct HomebrewRemoteOperationJournalTests {
    @Test("completed results retain opaque legacy recovery without reinterpreting it")
    func completedLegacyRecoveryRemainsTerminal() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistResultPending()
        try fixture.markCompleted(includeReceipt: true)
        let current = try #require(try fixture.journal.read())
        let offer = try decodeOperationOfferV1(current.offer)
        let context = try HomebrewContainmentRemoteRecoveryContext(
            plan: .init(operation: offer.operation, target: offer.target, references: [offer.target]),
            preState: HomebrewAuthoritativePackageState(entries: [])
        )
        var legacy = try context.canonicalBytes()
        let header = Data("brewmdm.homebrew-authoritative-state-recovery/v2".utf8)
        let range = try #require(legacy.range(of: header))
        legacy.replaceSubrange(range, with: Data("brewmdm.homebrew-authoritative-state-recovery/v1".utf8))
        try fixture.journal.write(try JournalEnvelopeV1(
            record: current.record, offer: current.offer,
            preflightRecord: current.preflightRecord,
            acknowledgementRequest: current.acknowledgementRequest,
            acknowledgementReceipt: current.acknowledgementReceipt,
            startRequest: current.startRequest, startReceipt: current.startReceipt,
            recoveryContext: legacy, report: current.report,
            resultPriorRecord: current.resultPriorRecord,
            result: current.result, resultReceipt: current.resultReceipt
        ))
        let retained = try #require(try fixture.journal.read())
        #expect(retained.recoveryContext == legacy)
        #expect(try decodeOperationJournalRecordV1(retained.record).terminalDisposition == "completed")
        #expect(throws: HomebrewContainmentCoordinatorError.invalidState) {
            try HomebrewContainmentRemoteRecoveryContext(canonicalBytes: legacy)
        }
        try fixture.committer.validateRecoveryCompatibility()
        let successor = try JournalFixture(ordinal: 1).offer
        _ = try fixture.committer.persistReceivedOffer(successor)
        let successorRecord = try decodeOperationJournalRecordV1(
            try #require(try fixture.journal.read()).record
        )
        #expect(successorRecord.operationId == successor.operationId)
        #expect(successorRecord.phase == "received")
    }

    @Test("absent journal is not execution authority")
    func absentIsNotAuthority() throws {
        let fixture = try JournalFixture()

        #expect(try fixture.journal.read() == nil)
    }

    @Test("absent journal evidence cannot authorize pending report delivery")
    func absentJournalCannotRecoverPendingReport() async throws {
        let fixture = try JournalFixture()

        let recovery = try await fixture.committer.recoverPendingReport(
            executionID: UUID(uuidString: fixture.report.executionId)!,
            report: fixture.report,
            canonicalDigest: fixture.reportDigest
        )

        #expect(recovery == .unavailableOrCorrupt)
    }

    @Test("a freshly constructed envelope validates on write and read")
    func freshEnvelopeValidates() async throws {
        let fixture = try JournalFixture()

        try await fixture.persistReportPending()

        #expect(try fixture.journal.read() != nil)
    }

    @Test("presentation transaction recovery has no phantom before canonical replacement")
    func presentationRecoveryBeforeJournalReplace() async throws {
        let fixture = try JournalFixture()
        let interrupted = DarwinHomebrewRemoteOperationJournal(testDirectory: fixture.directory.path) { boundary in
            if boundary == .beforeJournalReplace { throw HomebrewRemoteOperationJournalError.unavailable }
        }
        #expect(throws: HomebrewRemoteOperationJournalError.unavailable) {
            try interrupted.write(try fixture.reportPendingEnvelope())
        }
        let recovered = DarwinHomebrewRemoteOperationJournal(testDirectory: fixture.directory.path)
        #expect(try recovered.read() == nil)
        #expect(try recovered.presentationHistory().isEmpty)
    }

    @Test("presentation transaction replays exactly once after canonical replacement")
    func presentationRecoveryAfterJournalReplace() async throws {
        let fixture = try JournalFixture()
        let interrupted = DarwinHomebrewRemoteOperationJournal(testDirectory: fixture.directory.path) { boundary in
            if boundary == .afterJournalReplace { throw HomebrewRemoteOperationJournalError.unavailable }
        }
        #expect(throws: HomebrewRemoteOperationJournalError.unavailable) {
            try interrupted.write(try fixture.reportPendingEnvelope())
        }
        let recovered = DarwinHomebrewRemoteOperationJournal(testDirectory: fixture.directory.path)
        #expect(try recovered.read() != nil)
        let history = try recovered.presentationHistory()
        #expect(history.count == 1)
        #expect(try recovered.presentationHistory() == history)
    }

    @Test("presentation transaction recovery is idempotent after history application")
    func presentationRecoveryAfterHistoryApply() async throws {
        let fixture = try JournalFixture()
        let interrupted = DarwinHomebrewRemoteOperationJournal(testDirectory: fixture.directory.path) { boundary in
            if boundary == .afterHistoryApply { throw HomebrewRemoteOperationJournalError.unavailable }
        }
        #expect(throws: HomebrewRemoteOperationJournalError.unavailable) {
            try interrupted.write(try fixture.reportPendingEnvelope())
        }
        let recovered = DarwinHomebrewRemoteOperationJournal(testDirectory: fixture.directory.path)
        let history = try recovered.presentationHistory()
        #expect(history.count == 1)
        #expect(try recovered.read() != nil)
        #expect(try recovered.presentationHistory() == history)
        let bytes = try Data(contentsOf: fixture.directory.appending(path: "operation-presentation-history.v1"))
        let text = try #require(String(data: bytes, encoding: .utf8))
        #expect(!text.contains("operationId"))
        #expect(!text.contains(fixture.offer.operationId))
    }

    @Test("a received offer is durable before it becomes recovered execution input")
    func receivedOfferRoundTripsIntoStrictRemoteOperation() throws {
        let fixture = try JournalFixture()

        let persisted = try fixture.committer.persistReceivedOffer(fixture.offer)
        let envelope = try #require(try fixture.journal.read())
        let record = try decodeOperationJournalRecordV1(envelope.record)
        let recovered = try #require(try fixture.committer.recoverOperation())
        let canonicalOffer = try fixture.canonicalBytes(fixture.offer)

        #expect(record.phase == "received")
        #expect(envelope.offer == canonicalOffer)
        #expect(recovered == persisted)
        #expect(recovered.operationID.uuidString.lowercased() == fixture.offer.operationId)
        #expect(recovered.deliveryAttemptID.uuidString.lowercased()
            == fixture.offer.deliveryAttemptId)
    }

    @Test("an exact received offer replay preserves the original journal bytes")
    func exactReceivedOfferReplayPreservesEvidence() throws {
        let fixture = try JournalFixture()

        _ = try fixture.committer.persistReceivedOffer(fixture.offer)
        let before = try #require(try fixture.journal.read())
        _ = try fixture.committer.persistReceivedOffer(fixture.offer)
        let after = try #require(try fixture.journal.read())

        #expect(after.record == before.record)
        #expect(after.offer == before.offer)
        #expect(after.integrity == before.integrity)
    }

    @Test("a prelaunch policy change becomes a durable protocol failure request")
    func prelaunchFailureIsDurableAndBoundToTerminalRecord() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()

        try await fixture.committer.persistPrelaunchFailure(
            fixture.prelaunchFailure(.policyChanged)
        )

        let envelope = try #require(try fixture.journal.read())
        let record = try decodeOperationJournalRecordV1(envelope.record)
        let request = try decodeOperationFailureRequestV1(try #require(envelope.failureRequest))
        let journalDigest = try fixture.recordDigest(envelope.record)
        #expect(record.terminalDisposition == "prelaunch-failed")
        #expect(record.failureReason == "policy-changed")
        #expect(request.stage == "prelaunch")
        #expect(request.failureReason == "policy-changed")
        #expect(request.journalDigest == journalDigest)
        #expect(envelope.failureReceipt == nil)
        #expect(try fixture.committer.recoverOperation() == nil)
    }

    @Test("a post-start report-construction failure retains start evidence and failure request")
    func postStartFailureIsDurableAndBoundToTerminalRecord() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) }
        ))
        try await committer.acceptStart(fixture.startContext())

        try await committer.persistTerminalDecision(.failure(
            fixture.terminalFailure(.reportConstructionOrReservationUnavailable)
        ))

        let envelope = try #require(try fixture.journal.read())
        let record = try decodeOperationJournalRecordV1(envelope.record)
        let request = try decodeOperationFailureRequestV1(try #require(envelope.failureRequest))
        #expect(record.terminalDisposition == "post-start-failed")
        #expect(request.stage == "post-start")
        #expect(request.failureReason == "report-construction-or-reservation-unavailable")
        #expect(envelope.startReceipt != nil)
        #expect(envelope.report == nil)
        #expect(envelope.result == nil)
    }

    @Test("a pending failure replays durable bytes and only then permits a next offer")
    func failureReceiptPersistsBeforeNextOffer() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let requests = JournalBodies()
        let committer = fixture.makeCommitter(ports: fixture.ports(failure: { bytes in
            await requests.append(bytes)
            return try JournalFixture.failureReceipt(for: bytes)
        }))
        try await committer.persistPrelaunchFailure(fixture.prelaunchFailure(.policyChanged))
        let before = try #require(try fixture.journal.read())

        try await committer.deliverPendingFailure()
        let after = try #require(try fixture.journal.read())
        #expect(await requests.values == [try #require(before.failureRequest)])
        #expect(after.record == before.record)
        #expect(after.failureRequest == before.failureRequest)
        #expect(after.failureReceipt != nil)
        _ = try committer.persistReceivedOffer(fixture.offer)
    }

    @Test("each admitted no-start outcome persists report and result without fabricated start evidence")
    func admittedNoStartOutcomesPersistReportAndResult() async throws {
        let outcomes: [HomebrewContainmentOutcomeV1] = [
            .policyUnavailableOrCorrupt, .targetDenied, .predictionUnavailableOrAmbiguous,
            .predictedMemberDenied, .preStateChanged,
        ]
        for outcome in outcomes {
            let fixture = try JournalFixture()
            try fixture.persistReceived()
            let report = fixture.deniedReport(outcome)
            let digest = try canonicalHomebrewContainmentReportDigest(report)

            try await fixture.committer.persistTerminalDecision(.report(report, canonicalDigest: digest))
            let pending = try #require(try fixture.journal.read())
            let record = try decodeOperationJournalRecordV1(pending.record)
            #expect(record.terminalDisposition == "report-pending")
            #expect(record.preStateDigest == report.preStateDigest)
            #expect(pending.preflightRecord == nil)
            #expect(pending.acknowledgementRequest == nil)
            #expect(pending.startRequest == nil)
            #expect(pending.startReceipt == nil)
            #expect(pending.report != nil)
            #expect(try await fixture.committer.recoverPendingReport(
                executionID: UUID(uuidString: report.executionId)!, report: report,
                canonicalDigest: digest
            ) == .remoteDecisionDurablyCommittedOrReplayed)

            try await fixture.committer.persistReportDelivery(report: report, canonicalDigest: digest)
            let resultPending = try #require(try fixture.journal.read())
            #expect(try decodeOperationJournalRecordV1(resultPending.record).terminalDisposition
                == "result-pending")
            #expect(resultPending.startReceipt == nil)
            #expect(resultPending.result != nil)
        }
    }

    @Test("an executed outcome cannot enter the no-start report path")
    func executedOutcomeCannotEnterNoStartReportPath() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let report = fixture.deniedReport(.executedContained)

        await #expect(throws: HomebrewRemoteOperationJournalError.conflict) {
            try await fixture.committer.persistTerminalDecision(.report(
                report, canonicalDigest: try canonicalHomebrewContainmentReportDigest(report)
            ))
        }
    }

    @Test("report delivery advances report-pending to result-pending")
    func reportDeliveryAdvancesJournal() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistReportPending()
        let before = try #require(try fixture.journal.read())
        let beforeRecord = try decodeOperationJournalRecordV1(before.record)
        #expect(beforeRecord.terminalDisposition == "report-pending")
        #expect(before.result == nil)

        try await fixture.committer.persistReportDelivery(
            report: fixture.report,
            canonicalDigest: fixture.reportDigest
        )

        let after = try #require(try fixture.journal.read())
        let afterRecord = try decodeOperationJournalRecordV1(after.record)
        let result = try decodeOperationResultV1(try #require(after.result))
        #expect(afterRecord.terminalDisposition == "result-pending")
        #expect(afterRecord.resultDigest != nil)
        #expect(result.containmentReportDigest == fixture.reportDigestText)
    }

    @Test("an exact report delivery replay leaves the committed result unchanged")
    func exactReportDeliveryReplayIsIdempotent() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistResultPending()
        let first = try #require(try fixture.journal.read())

        try await fixture.committer.persistReportDelivery(
            report: fixture.report,
            canonicalDigest: fixture.reportDigest
        )

        let replayed = try #require(try fixture.journal.read())
        #expect(replayed.record == first.record)
        #expect(replayed.result == first.result)
    }

    @Test("a different report cannot replay a committed delivery")
    func mismatchedReportFailsClosed() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistResultPending()
        var different = fixture.report
        different.planDigest = JournalFixture.digestText(0x77)

        await #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            try await fixture.committer.persistReportDelivery(
                report: different,
                canonicalDigest: try canonicalHomebrewContainmentReportDigest(different)
            )
        }
    }

    @Test("a different report digest cannot replay a committed delivery")
    func mismatchedReportDigestFailsClosed() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistResultPending()

        await #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            try await fixture.committer.persistReportDelivery(
                report: fixture.report,
                canonicalDigest: Data(
                    repeating: 0x88,
                    count: Int(HomebrewContainmentReportV1Limits.digestBytes)
                )
            )
        }
    }

    @Test("a stored result for a different report cannot authorize latch clearance")
    func mismatchedStoredResultFailsClosed() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistResultPending()

        #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            try fixture.replaceStoredResultContainmentDigest(
                with: JournalFixture.digestText(0x99)
            )
        }
    }

    @Test("a stored result cannot substitute a different output manifest")
    func mismatchedStoredResultOutputManifestFailsClosed() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistResultPending()

        #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            try fixture.replaceStoredResultOutputManifest(with: OperationOutputManifestV1(
                disposition: "captured",
                chunkDigests: [JournalFixture.digestText(0x99)],
                aggregateDigest: JournalFixture.digestText(0x99),
                redactedBytes: 1,
                truncated: false
            ))
        }
    }

    @Test("completed state without result receipt fails closed")
    func completedWithoutReceiptFailsClosed() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistResultPending()

        #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            try fixture.markCompleted(includeReceipt: false)
        }
    }

    @Test("completed result evidence permits exact report delivery replay")
    func completedResultPermitsExactReplay() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistResultPending()
        try fixture.markCompleted(includeReceipt: true)
        let completed = try #require(try fixture.journal.read())

        try await fixture.committer.persistReportDelivery(
            report: fixture.report,
            canonicalDigest: fixture.reportDigest
        )

        let replayed = try #require(try fixture.journal.read())
        #expect(replayed.record == completed.record)
        #expect(replayed.result == completed.result)
    }

    @Test("an unknown outer envelope key fails closed")
    func unknownOuterEnvelopeKeyFailsClosed() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistReportPending()
        try fixture.rewriteRawEnvelope { bytes in
            var text = try #require(String(data: bytes, encoding: .utf8))
            text.insert(contentsOf: #""unknown":null,"#, at: text.index(after: text.startIndex))
            return Data(text.utf8)
        }

        #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            _ = try fixture.journal.read()
        }
    }

    @Test("a duplicate outer envelope key fails closed")
    func duplicateOuterEnvelopeKeyFailsClosed() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistReportPending()
        try fixture.rewriteRawEnvelope { bytes in
            var text = try #require(String(data: bytes, encoding: .utf8))
            text.insert(
                contentsOf: #""schema":"urn:brewmdm:macos-operation-journal-envelope:v1","#,
                at: text.index(after: text.startIndex)
            )
            return Data(text.utf8)
        }

        #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            _ = try fixture.journal.read()
        }
    }

    @Test("an oversized outer envelope is refused before decoding")
    func oversizedOuterEnvelopeFailsClosed() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistReportPending()
        try fixture.rewriteRawEnvelope { _ in
            Data(
                repeating: UInt8(ascii: " "),
                count: Int(JournalEnvelopeV1.maximumEncodedBytes) + 1
            )
        }

        #expect(throws: HomebrewRemoteOperationJournalError.unavailable) {
            _ = try fixture.journal.read()
        }
    }

    @Test("the acknowledgement request is durable before its first dispatch")
    func acknowledgementRequestIsDurableBeforeDispatch() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let bodies = JournalBodies()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { body in
                await bodies.append(body)
                throw JournalNetworkError.unavailable
            }
        ))

        await #expect(throws: HomebrewRemoteOperationClientError.deliveryFailed) {
            try await committer.acceptStart(fixture.startContext())
        }

        let retained = try #require(try fixture.journal.read())
        let dispatchedBodies = await bodies.values
        #expect(retained.acknowledgementRequest == dispatchedBodies.first)
        #expect(retained.acknowledgementReceipt == nil)
        #expect(try decodeOperationJournalRecordV1(retained.record).phase == "preflight-accepted")
    }

    @Test("restart replays the exact durable start request and never reconstructs it")
    func restartReplaysExactStartRequest() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let firstBodies = JournalBodies()
        let first = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { body in
                await firstBodies.append(body)
                throw JournalNetworkError.unavailable
            }
        ))
        await #expect(throws: HomebrewRemoteOperationClientError.deliveryFailed) {
            try await first.acceptStart(fixture.startContext())
        }
        let retained = try #require(try fixture.journal.read())
        let retainedRequest = try #require(retained.startRequest)
        let initiallyDispatched = await firstBodies.values
        #expect(initiallyDispatched.allSatisfy { $0 == retainedRequest })

        let replayBodies = JournalBodies()
        let replay = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { _ in Issue.record("durable acknowledgement must not replay"); return Data() },
            start: { body in
                await replayBodies.append(body)
                return try JournalFixture.startReceipt(for: body)
            }
        ))
        try await replay.acceptStart(fixture.startContext())

        let replayedBodies = await replayBodies.values
        #expect(replayedBodies == [retainedRequest])
        #expect(
            try decodeOperationJournalRecordV1(
                try #require(try fixture.journal.read()).record
            ).phase == "start-accepted"
        )
    }

    @Test("accepted start retains strict immutable recovery evidence")
    func acceptedStartRetainsRecoveryEvidence() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) },
            outputChunk: { try JournalFixture.outputChunkReceipt(for: $0) }
        ))

        try await committer.acceptStart(fixture.startContext())
        let recovered = try await committer.recoverStartAccepted(
            for: UUID(uuidString: fixture.offer.operationId)!
        )

        #expect(recovered.plan.target == fixture.offer.target)
        #expect(recovered.plan.references == [fixture.offer.target])
        #expect(recovered.preState.entries.isEmpty)
        #expect(recovered.preStateDigest == fixture.startContext().preStateDigest)
    }

    @Test("started execution persists a captured output manifest before result construction")
    func startedExecutionPersistsCapturedOutputBeforeResultConstruction() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) },
            outputChunk: { try JournalFixture.outputChunkReceipt(for: $0) }
        ))
        let start = fixture.startContext()
        try await committer.acceptStart(start)
        try await committer.beginOutputCapture()
        var report = fixture.report
        report.preStateDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            start.preStateDigest
        )
        let reportDigest = try canonicalHomebrewContainmentReportDigest(report)
        try await committer.persistTerminalDecision(.report(
            report, canonicalDigest: reportDigest
        ))
        let capture = HomebrewOperationOutputCapture(
            summary: OperationOutputSummaryV1(
                stdoutCategories: ["progress-install"], stderrCategories: [],
                termination: "succeeded"
            ),
            truncated: false,
            succeeded: true
        )

        try await committer.persistOutputCapture(capture)

        let captured = try #require(try fixture.journal.read())
        let manifest = try decodeOperationOutputManifestV1(
            try #require(captured.outputManifest)
        )
        #expect(manifest.disposition == "captured")
        #expect(captured.outputChunk != nil)
        #expect(captured.result == nil)

        try await committer.deliverPendingOutput()
        let delivered = try #require(try fixture.journal.read())
        #expect(delivered.outputChunkReceipt != nil)
        #expect(try decodeOperationJournalRecordV1(delivered.record).nextOutputOrdinal == 1)

        try await committer.persistReportDelivery(
            report: report, canonicalDigest: reportDigest
        )
        let terminal = try #require(try fixture.journal.read())
        let result = try decodeOperationResultV1(try #require(terminal.result))
        #expect(result.outputManifest == manifest)
    }

    @Test("captured output receipt is required before result construction")
    func capturedOutputReceiptIsRequiredBeforeResultConstruction() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) }
        ))
        let start = fixture.startContext()
        try await committer.acceptStart(start)
        try await committer.beginOutputCapture()
        var report = fixture.report
        report.preStateDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            start.preStateDigest
        )
        let reportDigest = try canonicalHomebrewContainmentReportDigest(report)
        try await committer.persistTerminalDecision(.report(
            report, canonicalDigest: reportDigest
        ))
        try await committer.persistOutputCapture(HomebrewOperationOutputCapture(
            summary: OperationOutputSummaryV1(
                stdoutCategories: ["progress-install"], stderrCategories: [],
                termination: "succeeded"
            ), truncated: false, succeeded: true
        ))

        await #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            try await committer.persistReportDelivery(
                report: report, canonicalDigest: reportDigest
            )
        }

        let pending = try #require(try fixture.journal.read())
        let record = try decodeOperationJournalRecordV1(pending.record)
        #expect(record.terminalDisposition == "report-pending")
        #expect(pending.result == nil)
        #expect(pending.outputChunkReceipt == nil)
    }

    @Test("output capture replay requires the exact retained manifest")
    func outputCaptureReplayRequiresExactManifest() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) }
        ))
        let start = fixture.startContext()
        try await committer.acceptStart(start)
        try await committer.beginOutputCapture()
        var report = fixture.report
        report.preStateDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            start.preStateDigest
        )
        try await committer.persistTerminalDecision(.report(
            report, canonicalDigest: try canonicalHomebrewContainmentReportDigest(report)
        ))
        try await committer.persistOutputCapture(HomebrewOperationOutputCapture(
            summary: OperationOutputSummaryV1(
                stdoutCategories: ["progress-install"], stderrCategories: [],
                termination: "succeeded"
            ), truncated: false, succeeded: true
        ))

        await #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            try await committer.persistOutputCapture(HomebrewOperationOutputCapture(
                summary: OperationOutputSummaryV1(
                    stdoutCategories: ["warning"], stderrCategories: [],
                    termination: "succeeded"
                ), truncated: false, succeeded: true
            ))
        }
    }

    @Test("accepted start can durably mark output capture before process execution")
    func acceptedStartCanDurablyMarkOutputCapture() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) }
        ))
        try await committer.acceptStart(fixture.startContext())

        try await committer.beginOutputCapture()

        let record = try decodeOperationJournalRecordV1(
            try #require(try fixture.journal.read()).record
        )
        #expect(record.outputCaptureStarted)
    }

    @Test("marked output capture survives the terminal containment report")
    func markedOutputCaptureSurvivesTerminalContainmentReport() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) }
        ))
        let start = fixture.startContext()
        try await committer.acceptStart(start)
        try await committer.beginOutputCapture()
        var report = fixture.report
        report.preStateDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            start.preStateDigest
        )

        try await committer.persistTerminalDecision(.report(
            report, canonicalDigest: try canonicalHomebrewContainmentReportDigest(report)
        ))

        let record = try decodeOperationJournalRecordV1(
            try #require(try fixture.journal.read()).record
        )
        #expect(record.terminalDisposition == "report-pending")
        #expect(record.outputCaptureStarted)
    }

    @Test("terminal report recovery replaces an interrupted capture with a truncated safe summary")
    func terminalReportRecoveryReplacesInterruptedCapture() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) }
        ))
        let start = fixture.startContext()
        try await committer.acceptStart(start)
        try await committer.beginOutputCapture()
        var report = fixture.report
        report.preStateDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            start.preStateDigest
        )
        let reportDigest = try canonicalHomebrewContainmentReportDigest(report)
        try await committer.persistTerminalDecision(.report(
            report, canonicalDigest: reportDigest
        ))

        let recovered = try #require(try await committer.recoverInterruptedOutputCapture())

        #expect(recovered.truncated)
        #expect(recovered.summary.termination == "io-failed")
        try await committer.persistOutputCapture(recovered)
        let envelope = try #require(try fixture.journal.read())
        let manifest = try decodeOperationOutputManifestV1(
            try #require(envelope.outputManifest)
        )
        #expect(manifest.disposition == "truncated")
    }

    @Test("corrupt accepted-start recovery evidence is never reconstructed")
    func corruptAcceptedStartRecoveryEvidenceFailsClosed() async throws {
        let fixture = try JournalFixture()
        try fixture.persistReceived()
        let committer = fixture.makeCommitter(ports: fixture.ports(
            acknowledge: { try JournalFixture.acknowledgementReceipt(for: $0) },
            start: { try JournalFixture.startReceipt(for: $0) }
        ))
        try await committer.acceptStart(fixture.startContext())
        try fixture.rewriteRawEnvelope { bytes in Data(bytes.dropLast()) }

        await #expect(throws: HomebrewRemoteOperationJournalError.corrupt) {
            _ = try await committer.recoverStartAccepted(
                for: UUID(uuidString: fixture.offer.operationId)!
            )
        }
    }

    @Test("an exact terminal report decision replay is a no-op")
    func exactTerminalDecisionReplayIsNoOp() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistReportPending()
        let before = try #require(try fixture.journal.read())

        try await fixture.committer.persistTerminalDecision(.report(
            fixture.report,
            canonicalDigest: fixture.reportDigest
        ))

        let after = try #require(try fixture.journal.read())
        #expect(after.record == before.record)
        #expect(after.report == before.report)
    }

    @Test("an unequal late terminal report decision conflicts")
    func unequalLateTerminalDecisionConflicts() async throws {
        let fixture = try JournalFixture()
        try await fixture.persistReportPending()
        var changed = fixture.report
        changed.planDigest = JournalFixture.digestText(0x71)

        await #expect(throws: HomebrewRemoteOperationJournalError.conflict) {
            try await fixture.committer.persistTerminalDecision(.report(
                changed,
                canonicalDigest: try canonicalHomebrewContainmentReportDigest(changed)
            ))
        }
    }

    @Test("a valid containment report larger than one transport message round-trips")
    func largeValidContainmentReportRoundTrips() async throws {
        let changes = (0 ..< 1_000).map { index in
            HomebrewContainmentChangeV1(
                reference: HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: String(format: "homebrew/core/pkg%05d", index)
                ),
                change: .added,
                admission: .admitted
            )
        }
        let fixture = try JournalFixture(unexpectedChanges: changes)
        let reportBytes = try JSONEncoder().encode(fixture.report)
        #expect(reportBytes.count > Int(OperationTransportLimitsV1.messageIngressBytes))

        try await fixture.persistReportPending()

        let stored = try #require(try fixture.journal.read())
        #expect(try decodeHomebrewContainmentReportV1(try #require(stored.report)) == fixture.report)
    }

    @Test("presentation history retains exactly the generated bound on disk")
    func presentationHistoryPhysicallyRetainsNewestBound() throws {
        let root = try JournalFixture()
        var expectedTargets: [String] = []
        for ordinal in 0...Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount) {
            let fixture = try JournalFixture(sharedDirectory: root.directory, ordinal: ordinal)
            try fixture.journal.write(try fixture.reportPendingEnvelope())
            expectedTargets.append(String(format: "homebrew/core/pkg%03d", ordinal))
        }

        let reloaded = DarwinHomebrewRemoteOperationJournal(testDirectory: root.directory.path)
        let history = try reloaded.presentationHistory()
        #expect(history.count == Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount))
        #expect(history.map(\.targetIdentity) == Array(expectedTargets.dropFirst()))
        let bytes = try Data(contentsOf: root.directory.appending(path: "operation-presentation-history.v1"))
        let text = try #require(String(data: bytes, encoding: .utf8))
        #expect(!text.contains("operationId"))
        #expect(!text.contains("deliveryAttemptId"))
        #expect(!text.contains("journal"))
    }
}

private final class JournalFixture {
    let directory: URL
    let journal: DarwinHomebrewRemoteOperationJournal
    let committer: HomebrewRemoteOperationJournalCommitter
    let offer: OperationOfferV1
    let report: HomebrewContainmentReportV1
    let reportDigest: Data
    let reportDigestText: String
    private let ownsDirectory: Bool

    init(
        unexpectedChanges: [HomebrewContainmentChangeV1] = [],
        sharedDirectory: URL? = nil,
        ordinal: Int = 0
    ) throws {
        if let sharedDirectory {
            directory = sharedDirectory
            ownsDirectory = false
        } else {
            directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "brewmdm-journal-\(UUID().uuidString)")
            ownsDirectory = true
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            do { try Self.secureFixtureDirectory(directory) }
            catch { try? FileManager.default.removeItem(at: directory); throw error }
        }
        journal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path)
        let client = HomebrewRemoteOperationClient(
            ports: HomebrewRemoteOperationHTTPPorts(
                receiveOffer: { nil },
                acknowledge: { _ in Data() },
                start: { _ in Data() },
                outputChunk: { _ in Data() },
                result: { _ in Data() }
            ),
            now: { 100 }
        )
        committer = HomebrewRemoteOperationJournalCommitter(
            journal: journal,
            client: client,
            now: { 100 }
        )
        offer = try buildOperationOfferV1(OperationOfferDraftV1(
            operationId: String(format: "10000000-0000-4000-8000-%012d", ordinal + 1),
            deliveryAttemptId: String(format: "20000000-0000-4000-8000-%012d", ordinal + 1),
            requestDigest: Self.digestText(0x10),
            targetBinding: TargetBindingV1(
                endpointId: "30000000-0000-4000-8000-000000000001",
                deviceKeyId: "40000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: Self.digestText(0x20),
                authorityVersion: 1
            ),
            operation: .install,
            target: HomebrewPackageReferenceV1(
                kind: .formula,
                identity: String(format: "homebrew/core/pkg%03d", ordinal)
            ),
            policyIdentity: PolicyIdentityV1(
                effectiveRevision: 7,
                authenticatedEnvelopeDigest: Self.digestText(0x30)
            ),
            offeredAt: 1,
            leaseExpiresAt: 2
        ))
        report = HomebrewContainmentReportV1(
            executionId: offer.operationId,
            operation: .install,
            target: offer.target,
            effectiveRevision: offer.policyIdentity.effectiveRevision,
            authenticatedEnvelopeDigest: offer.policyIdentity.authenticatedEnvelopeDigest,
            planDigest: Self.digestText(0x40),
            preStateDigest: Self.digestText(0x50),
            postStateDigest: Self.digestText(0x60),
            outcome: .executedContained,
            unexpectedChanges: unexpectedChanges
        )
        reportDigest = try canonicalHomebrewContainmentReportDigest(report)
        reportDigestText = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            reportDigest
        )
    }

    deinit {
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    func persistReportPending() async throws {
        try journal.write(try reportPendingEnvelope())
    }

    func persistReceived() throws {
        try journal.write(try JournalEnvelopeV1(
            record: receivedRecord(),
            offer: canonicalBytes(offer)
        ))
    }

    func startContext() -> HomebrewContainmentRemoteStartContext {
        let recoveryContext = try! HomebrewContainmentRemoteRecoveryContext(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: offer.target,
                references: [offer.target]
            ),
            preState: HomebrewAuthoritativePackageState(entries: [])
        )
        return HomebrewContainmentRemoteStartContext(
            operationID: UUID(uuidString: offer.operationId)!,
            deliveryAttemptID: UUID(uuidString: offer.deliveryAttemptId)!,
            canonicalOfferDigest: try! DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                offer.offerDigest,
                expectedByteCount: Int(CommandLimitsV1.digestBytes)
            ),
            operation: .install,
            target: offer.target,
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(
                effectiveRevision: offer.policyIdentity.effectiveRevision,
                authenticatedEnvelopeDigest:
                    offer.policyIdentity.authenticatedEnvelopeDigest
            ),
            preStateDigest: recoveryContext.preStateDigest,
            recoveryContext: recoveryContext
        )
    }

    func makeCommitter(
        ports: HomebrewRemoteOperationHTTPPorts
    ) -> HomebrewRemoteOperationJournalCommitter {
        HomebrewRemoteOperationJournalCommitter(
            journal: journal,
            client: HomebrewRemoteOperationClient(
                ports: ports,
                now: { 100 },
                wait: { _ in }
            ),
            now: { 100 }
        )
    }

    func ports(
        acknowledge: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        start: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        outputChunk: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        result: @escaping @Sendable (Data) async throws -> Data = { _ in Data() },
        failure: @escaping @Sendable (Data) async throws -> Data = { _ in Data() }
    ) -> HomebrewRemoteOperationHTTPPorts {
        HomebrewRemoteOperationHTTPPorts(
            receiveOffer: { nil }, acknowledge: acknowledge, start: start,
            outputChunk: outputChunk, result: result, failure: failure
        )
    }

    func prelaunchFailure(
        _ failure: HomebrewContainmentRemotePrelaunchFailure
    ) -> HomebrewContainmentRemotePrelaunchFailureContext {
        .init(
            operationID: UUID(uuidString: offer.operationId)!,
            deliveryAttemptID: UUID(uuidString: offer.deliveryAttemptId)!,
            canonicalOfferDigest: try! DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                offer.offerDigest, expectedByteCount: Int(CommandLimitsV1.digestBytes)
            ),
            failure: failure
        )
    }

    func terminalFailure(
        _ failure: HomebrewContainmentRemoteTerminalFailure
    ) -> HomebrewContainmentRemoteTerminalFailureContext {
        .init(
            operationID: UUID(uuidString: offer.operationId)!,
            deliveryAttemptID: UUID(uuidString: offer.deliveryAttemptId)!,
            canonicalOfferDigest: try! DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                offer.offerDigest, expectedByteCount: Int(CommandLimitsV1.digestBytes)
            ),
            failure: failure
        )
    }

    func deniedReport(_ outcome: HomebrewContainmentOutcomeV1) -> HomebrewContainmentReportV1 {
        .init(
            executionId: offer.operationId,
            operation: .install,
            target: offer.target,
            effectiveRevision: offer.policyIdentity.effectiveRevision,
            authenticatedEnvelopeDigest: offer.policyIdentity.authenticatedEnvelopeDigest,
            planDigest: Self.digestText(0x40),
            preStateDigest: Self.digestText(0x50),
            postStateDigest: nil,
            outcome: outcome,
            unexpectedChanges: []
        )
    }

    func recordDigest(_ bytes: Data) throws -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashOperationV1(.journalRecord(try decodeOperationJournalRecordV1(bytes)))
        )
    }

    static func acknowledgementReceipt(for bytes: Data) throws -> Data {
        let request = try decodeOperationAcknowledgementRequestV1(bytes)
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_acknowledgement_receipt,
            "protocolVersion": 1,
            "operationId": request.operationId,
            "deliveryAttemptId": request.deliveryAttemptId,
            "offerDigest": request.offerDigest,
            "journalDigest": request.journalDigest,
            "state": "acknowledged",
            "acceptedAt": 100,
        ], options: [.sortedKeys])
    }

    static func startReceipt(for bytes: Data) throws -> Data {
        let request = try decodeOperationStartRequestV1(bytes)
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_start_receipt,
            "protocolVersion": 1,
            "operationId": request.operationId,
            "deliveryAttemptId": request.deliveryAttemptId,
            "offerDigest": request.offerDigest,
            "state": "running",
            "policyIdentity": [
                "effectiveRevision": request.policyIdentity.effectiveRevision,
                "authenticatedEnvelopeDigest":
                    request.policyIdentity.authenticatedEnvelopeDigest,
            ],
            "acceptedAt": 100,
        ], options: [.sortedKeys])
    }

    static func outputChunkReceipt(for bytes: Data) throws -> Data {
        let chunk = try decodeOperationOutputChunkV1(bytes)
        return try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_output_chunk_receipt,
            "protocolVersion": 1,
            "operationId": chunk.operationId,
            "deliveryAttemptId": chunk.deliveryAttemptId,
            "offerDigest": chunk.offerDigest,
            "ordinal": chunk.ordinal,
            "payloadDigest": chunk.payloadDigest,
            "acceptedAt": 100,
        ], options: [.sortedKeys])
    }

    static func failureReceipt(for bytes: Data) throws -> Data {
        let request = try decodeOperationFailureRequestV1(bytes)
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
            "acceptedAt": 100,
        ], options: [.sortedKeys])
    }

    func persistResultPending() async throws {
        try await persistReportPending()
        try await committer.persistReportDelivery(
            report: report,
            canonicalDigest: reportDigest
        )
    }

    func rewriteRawEnvelope(_ transform: (Data) throws -> Data) throws {
        let url = directory.appending(path: "homebrew-remote-operation.v1")
        let replacement = try transform(Data(contentsOf: url))
        let descriptor = open(url.path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw JournalFixtureError.unavailable }
        defer { _ = close(descriptor) }
        try replacement.withUnsafeBytes { buffer in
            guard var base = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let count = Darwin.write(descriptor, base, remaining)
                guard count > 0 else { throw JournalFixtureError.unavailable }
                base = base.advanced(by: count)
                remaining -= count
            }
        }
        guard fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
            throw JournalFixtureError.unavailable
        }
    }

    func replaceStoredResultContainmentDigest(with digest: String) throws {
        let current = try #require(try journal.read())
        let stored = try decodeOperationResultV1(try #require(current.result))
        let replacement = OperationResultV1(
            operationId: stored.operationId,
            deliveryAttemptId: stored.deliveryAttemptId,
            offerDigest: stored.offerDigest,
            journalDigest: stored.journalDigest,
            postStateDigest: stored.postStateDigest,
            containmentReportDigest: digest,
            outputManifest: stored.outputManifest,
            completedAt: stored.completedAt
        )
        let resultBytes = try JSONEncoder().encode(replacement)
        let record = try replacingRecordFields(current.record, with: [
            "resultDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                try hashOperationV1(.result(replacement))
            ),
        ])
        try journal.write(try JournalEnvelopeV1(
            record: record,
            offer: current.offer,
            preflightRecord: current.preflightRecord,
            acknowledgementRequest: current.acknowledgementRequest,
            acknowledgementReceipt: current.acknowledgementReceipt,
            startRequest: current.startRequest,
            startReceipt: current.startReceipt,
            report: current.report,
            resultPriorRecord: current.resultPriorRecord,
            result: resultBytes,
            resultReceipt: current.resultReceipt
        ))
    }

    func replaceStoredResultOutputManifest(with manifest: OperationOutputManifestV1) throws {
        let current = try #require(try journal.read())
        let stored = try decodeOperationResultV1(try #require(current.result))
        let replacement = OperationResultV1(
            operationId: stored.operationId,
            deliveryAttemptId: stored.deliveryAttemptId,
            offerDigest: stored.offerDigest,
            journalDigest: stored.journalDigest,
            postStateDigest: stored.postStateDigest,
            containmentReportDigest: stored.containmentReportDigest,
            outputManifest: manifest,
            completedAt: stored.completedAt
        )
        let resultBytes = try JSONEncoder().encode(replacement)
        let record = try replacingRecordFields(current.record, with: [
            "resultDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                try hashOperationV1(.result(replacement))
            ),
        ])
        try journal.write(try JournalEnvelopeV1(
            record: record,
            offer: current.offer,
            preflightRecord: current.preflightRecord,
            acknowledgementRequest: current.acknowledgementRequest,
            acknowledgementReceipt: current.acknowledgementReceipt,
            startRequest: current.startRequest,
            startReceipt: current.startReceipt,
            report: current.report,
            resultPriorRecord: current.resultPriorRecord,
            result: resultBytes,
            resultReceipt: current.resultReceipt
        ))
    }

    func markCompleted(includeReceipt: Bool) throws {
        let current = try #require(try journal.read())
        let result = try decodeOperationResultV1(try #require(current.result))
        let record = try replacingRecordFields(current.record, with: [
            "terminalDisposition": "completed",
        ])
        let receipt: Data? = if includeReceipt {
            try JSONSerialization.data(withJSONObject: [
                "schemaId": OperationSchemaIDsV1.operation_result_receipt,
                "protocolVersion": 1,
                "operationId": result.operationId,
                "deliveryAttemptId": result.deliveryAttemptId,
                "offerDigest": result.offerDigest,
                "containmentReportDigest": result.containmentReportDigest,
                "outputManifestDigest":
                    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                        try hashOperationV1(.outputManifest(result.outputManifest))
                    ),
                "targetState": "succeeded",
                "acceptedAt": 101,
            ], options: [.sortedKeys])
        } else {
            nil
        }
        try journal.write(try JournalEnvelopeV1(
            record: record,
            offer: current.offer,
            preflightRecord: current.preflightRecord,
            acknowledgementRequest: current.acknowledgementRequest,
            acknowledgementReceipt: current.acknowledgementReceipt,
            startRequest: current.startRequest,
            startReceipt: current.startReceipt,
            report: current.report,
            resultPriorRecord: current.resultPriorRecord,
            result: current.result,
            resultReceipt: receipt
        ))
    }

    func reportPendingEnvelope() throws -> JournalEnvelopeV1 {
        let preflight = try preflightRecord()
        let journalDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashOperationV1(.journalRecord(
                try decodeOperationJournalRecordV1(preflight)
            ))
        )
        let acknowledgementRequest = try canonicalBytes(
            OperationAcknowledgementRequestV1(
                operationId: offer.operationId,
                deliveryAttemptId: offer.deliveryAttemptId,
                offerDigest: offer.offerDigest,
                journalDigest: journalDigest,
                acknowledgedAt: 2
            )
        )
        let acknowledgementReceipt = try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_acknowledgement_receipt,
            "protocolVersion": 1,
            "operationId": offer.operationId,
            "deliveryAttemptId": offer.deliveryAttemptId,
            "offerDigest": offer.offerDigest,
            "journalDigest": journalDigest,
            "state": "acknowledged",
            "acceptedAt": 2,
        ], options: [.sortedKeys])
        _ = try decodeOperationAcknowledgementReceiptV1(acknowledgementReceipt)
        let startRequest = try canonicalBytes(OperationStartRequestV1(
            operationId: offer.operationId,
            deliveryAttemptId: offer.deliveryAttemptId,
            offerDigest: offer.offerDigest,
            journalDigest: journalDigest,
            policyIdentity: offer.policyIdentity,
            preStateDigest: report.preStateDigest,
            requestedAt: 2
        ))
        let startReceipt = try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_start_receipt,
            "protocolVersion": 1,
            "operationId": offer.operationId,
            "deliveryAttemptId": offer.deliveryAttemptId,
            "offerDigest": offer.offerDigest,
            "state": "running",
            "policyIdentity": [
                "effectiveRevision": offer.policyIdentity.effectiveRevision,
                "authenticatedEnvelopeDigest":
                    offer.policyIdentity.authenticatedEnvelopeDigest,
            ],
            "acceptedAt": 2,
        ], options: [.sortedKeys])
        let startReceiptValue = try decodeOperationStartReceiptV1(startReceipt)
        let record = try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_journal_record,
            "protocolVersion": 1,
            "operationId": offer.operationId,
            "deliveryAttemptId": offer.deliveryAttemptId,
            "offerDigest": offer.offerDigest,
            "targetBinding": [
                "endpointId": offer.targetBinding.endpointId,
                "deviceKeyId": offer.targetBinding.deviceKeyId,
                "deviceKeyFingerprint": offer.targetBinding.deviceKeyFingerprint,
                "authorityVersion": offer.targetBinding.authorityVersion,
            ],
            "phase": "terminal",
            "policyIdentity": [
                "effectiveRevision": offer.policyIdentity.effectiveRevision,
                "authenticatedEnvelopeDigest":
                    offer.policyIdentity.authenticatedEnvelopeDigest,
            ],
            "preStateDigest": report.preStateDigest,
            "startReceiptDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                try hashOperationV1(.startReceipt(startReceiptValue))
            ),
            "containmentReportDigest": reportDigestText,
            "resultDigest": NSNull(),
            "terminalDisposition": "report-pending",
            "failureReason": NSNull(),
            "outputCaptureStarted": false,
            "nextOutputOrdinal": 0,
            "updatedAt": 3,
        ], options: [.sortedKeys])
        _ = try decodeOperationJournalRecordV1(record)
        return try JournalEnvelopeV1(
            record: record,
            offer: JSONEncoder().encode(offer),
            preflightRecord: preflight,
            acknowledgementRequest: acknowledgementRequest,
            acknowledgementReceipt: acknowledgementReceipt,
            startRequest: startRequest,
            startReceipt: startReceipt,
            report: try encodedReport()
        )
    }

    private func preflightRecord() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_journal_record,
            "protocolVersion": 1,
            "operationId": offer.operationId,
            "deliveryAttemptId": offer.deliveryAttemptId,
            "offerDigest": offer.offerDigest,
            "targetBinding": [
                "endpointId": offer.targetBinding.endpointId,
                "deviceKeyId": offer.targetBinding.deviceKeyId,
                "deviceKeyFingerprint": offer.targetBinding.deviceKeyFingerprint,
                "authorityVersion": offer.targetBinding.authorityVersion,
            ],
            "phase": "preflight-accepted",
            "policyIdentity": [
                "effectiveRevision": offer.policyIdentity.effectiveRevision,
                "authenticatedEnvelopeDigest":
                    offer.policyIdentity.authenticatedEnvelopeDigest,
            ],
            "preStateDigest": report.preStateDigest,
            "startReceiptDigest": NSNull(),
            "containmentReportDigest": NSNull(),
            "resultDigest": NSNull(),
            "terminalDisposition": NSNull(),
            "failureReason": NSNull(),
            "outputCaptureStarted": false,
            "nextOutputOrdinal": 0,
            "updatedAt": 2,
        ], options: [.sortedKeys])
    }

    private func receivedRecord() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schemaId": OperationSchemaIDsV1.operation_journal_record,
            "protocolVersion": 1,
            "operationId": offer.operationId,
            "deliveryAttemptId": offer.deliveryAttemptId,
            "offerDigest": offer.offerDigest,
            "targetBinding": [
                "endpointId": offer.targetBinding.endpointId,
                "deviceKeyId": offer.targetBinding.deviceKeyId,
                "deviceKeyFingerprint": offer.targetBinding.deviceKeyFingerprint,
                "authorityVersion": offer.targetBinding.authorityVersion,
            ],
            "phase": "received",
            "policyIdentity": [
                "effectiveRevision": offer.policyIdentity.effectiveRevision,
                "authenticatedEnvelopeDigest":
                    offer.policyIdentity.authenticatedEnvelopeDigest,
            ],
            "preStateDigest": NSNull(),
            "startReceiptDigest": NSNull(),
            "containmentReportDigest": NSNull(),
            "resultDigest": NSNull(),
            "terminalDisposition": NSNull(),
            "failureReason": NSNull(),
            "outputCaptureStarted": false,
            "nextOutputOrdinal": 0,
            "updatedAt": 1,
        ], options: [.sortedKeys])
    }

    func canonicalBytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func encodedReport() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(report)
    }

    private func replacingRecordFields(
        _ record: Data,
        with replacements: [String: Any]
    ) throws -> Data {
        var object = try #require(
            JSONSerialization.jsonObject(with: record) as? [String: Any]
        )
        for (key, value) in replacements { object[key] = value }
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        _ = try decodeOperationJournalRecordV1(bytes)
        return bytes
    }

    static func digestText(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(
                repeating: byte,
                count: Int(HomebrewContainmentReportV1Limits.digestBytes)
            )
        )
    }

    private static func secureFixtureDirectory(_ directory: URL) throws {
        guard chmod(directory.path, S_IRWXU) == 0 else {
            throw JournalFixtureError.unavailable
        }
        var status = stat()
        guard lstat(directory.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == getuid(),
              (status.st_mode & 0o7777) == S_IRWXU
        else {
            throw JournalFixtureError.unavailable
        }
    }
}

private enum JournalFixtureError: Error {
    case unavailable
}

private enum JournalNetworkError: Error { case unavailable }

private actor JournalBodies {
    private(set) var values: [Data] = []
    func append(_ value: Data) { values.append(value) }
}
