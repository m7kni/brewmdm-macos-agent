import BrewMDMEndpointUpdate
import BrewMDMLogging
import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMDaemon

@Suite("Endpoint update poll diagnostics")
struct BrewMDMEndpointUpdatePollDiagnosticTests {
    private struct UnknownFailure: Error {}

    private struct ResolveFixtureTransport: EndpointUpdateHTTPTransport {
        let response: EndpointUpdateHTTPResponse

        func send(_ request: EndpointUpdateHTTPRequest) async throws -> EndpointUpdateHTTPResponse {
            response
        }
    }

    @Test("every rejection class produces its own reason code")
    func distinctReasonCodePerRejectionClass() {
        // The point of macos-agent#39: these all used to be indistinguishable
        // from a healthy endpoint with no update available.
        let cases: [(Error, BrewMDMEndpointLogStage, BrewMDMEndpointLogStage, BrewMDMEndpointLogCause)] = [
            (EndpointUpdateStagingError.rejected, .staging, .staging, .manifestRejected),
            (EndpointUpdateStagingError.expired, .staging, .staging, .manifestExpired),
            (EndpointUpdateStagingError.rollbackFloor, .staging, .staging, .rollbackFloor),
            (EndpointUpdateStagingError.persistence, .staging, .staging, .persistence),
            (EndpointUpdateStoreError.persistence, .receiptDrain, .receiptDrain, .persistence),
            (EndpointUpdateStagingCompositionError.stagedPackageConflict, .staging, .staging, .stagedPackageConflict),
            (
                EndpointUpdateStagingStepFailure(step: .stagedRead, underlying: EndpointUpdateStagingError.rejected),
                .staging, .stagedRead, .manifestRejected
            ),
            (
                EndpointUpdateStagingStepFailure(step: .admission, underlying: EndpointUpdateStagingError.rejected),
                .staging, .admission, .manifestRejected
            ),
            (
                EndpointUpdateStagingStepFailure(step: .stageWrite, underlying: EndpointUpdateStagingError.persistence),
                .staging, .stageWrite, .persistence
            ),
            (EndpointUpdateStagingCompositionError.receiptConflict, .staging, .staging, .receiptConflict),
            (EndpointUpdateStagingCompositionError.rollbackSourceAbsent, .staging, .staging, .rollbackSourceAbsent),
            (EndpointUpdateReceiptJournalError.invalidManifestID, .receiptDrain, .receiptDrain, .invalidManifestIdentifier),
            (EndpointUpdateReceiptJournalError.conflict, .receiptDrain, .receiptDrain, .receiptConflict),
            (EndpointUpdatePackageDownloadError.transportFailed, .staging, .download, .transportFailure),
            (EndpointUpdatePackageDownloadError.unexpectedHeaders, .staging, .download, .invalidResponse),
            (EndpointUpdatePackageDownloadError.rejected, .staging, .download, .packageRejected),
            (EndpointUpdatePackageDownloadError.unexpectedStatus(503), .staging, .download, .httpStatus(503)),
            (EndpointUpdatePackageAssessmentError.rejected, .staging, .assessment, .assessmentRejected),
            (EndpointUpdatePackageAssessmentError.persistence, .staging, .assessment, .persistence),
            (EndpointUpdateDeliveryError.strictDecodeFailed, .resolve, .resolve, .resolveWireContract),
            (EndpointUpdateDeliveryError.transportFailed, .resolve, .resolve, .transportFailure),
            (EndpointUpdateDeliveryError.unexpectedStatus(500), .resolve, .resolve, .httpStatus(500)),
            (EndpointUpdateAuthenticationError.unauthorized, .staging, .session, .sessionUnavailable),
            (UnknownFailure(), .terminalReconcile, .terminalReconcile, .unclassified),
        ]

        var seen = Set<String>()
        for (error, inputStage, expectedStage, expectedCause) in cases {
            let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(error: error, stage: inputStage)
            #expect(diagnostic.stage == expectedStage)
            #expect(diagnostic.cause == expectedCause)
            seen.insert(diagnostic.record.message)
        }
        // No two rejection classes may collapse onto the same log line -- that
        // collapse is the defect. Asserting against the case count keeps this
        // true as classes are added.
        #expect(seen.count == cases.count)
    }

    private struct ResolveRefusalFixture {
        let response: EndpointUpdateHTTPResponse
        let expectedCause: String

        init(
            contentType: String?, contentEncoding: String?, cacheControl: String?,
            body: Data, expectedCause: String
        ) {
            response = EndpointUpdateHTTPResponse(
                statusCode: 200, contentType: contentType, contentEncoding: contentEncoding,
                cacheControl: cacheControl, body: body
            )
            self.expectedCause = expectedCause
        }
    }

    @Test("resolve 200 diagnostics distinguish response checks without retaining response data")
    func resolveResponseRefusalsAreAttributed() async {
        let validBody = Data(#"{"assignment":null,"rollbackAssignment":null,"pollAfterSeconds":300}"#.utf8)
        let cases: [ResolveRefusalFixture] = [
            .init(contentType: "text/plain", contentEncoding: nil, cacheControl: "no-store",
                  body: validBody, expectedCause: "resolve-content-type"),
            .init(contentType: "application/json", contentEncoding: "identity", cacheControl: "no-store",
                  body: validBody, expectedCause: "resolve-content-encoding"),
            .init(contentType: "application/json", contentEncoding: nil, cacheControl: "no-cache",
                  body: validBody, expectedCause: "resolve-cache-control"),
            .init(contentType: "application/json", contentEncoding: nil, cacheControl: "no-store",
                  body: Data("synthetic malformed body".utf8), expectedCause: "resolve-wire-contract"),
        ]
        for fixture in cases {
            let client = EndpointUpdateDeliveryClient(transport: ResolveFixtureTransport(response: fixture.response))
            do {
                _ = try await client.resolve()
                Issue.record("resolve should refuse the response")
            } catch {
                let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(error: EndpointUpdateStagingStepFailure(
                    step: .resolve, underlying: error
                ))
                #expect(
                    diagnostic.record.message
                        == "event=endpoint-update-poll-failed stage=resolve cause=\(fixture.expectedCause)"
                )
                #expect(diagnostic.wireFailure == nil)
            }
        }
    }

    @Test("a staged error reports the phase it was thrown from, not the fallback")
    func stagedErrorOverridesTheFallbackStage() {
        let staged = BrewMDMEndpointUpdatePollStagedError(
            stage: .terminalReconcile,
            underlying: EndpointUpdateStagingError.persistence
        )
        let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(error: staged)
        #expect(diagnostic.stage == .terminalReconcile)
        #expect(diagnostic.cause == .persistence)
        #expect(
            diagnostic.record.message
                == "event=endpoint-update-poll-failed stage=terminal-reconcile cause=persistence"
        )
    }

    @Test("the staging step overrides the coarser phase, and separates the sites that share an error")
    func stagingStepOverridesThePhase() {
        // The whole point: `rejected` is thrown by the staged read, by admission
        // and by revalidation. Reporting `staging` for all three is what made a
        // real diagnosis impossible on 2026-08-10 even with reason codes in place.
        for step in [EndpointUpdateStagingStep.stagedRead, .receiptRead] {
            let wrapped = BrewMDMEndpointUpdatePollStagedError(
                stage: .staging,
                underlying: EndpointUpdateStagingStepFailure(
                    step: step,
                    underlying: EndpointUpdateStagingError.rejected
                )
            )
            let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(error: wrapped)
            #expect(diagnostic.cause == .manifestRejected)
            #expect(diagnostic.stage.rawValue == step.rawValue)
        }
    }

    @Test("each admission guard reports its own cause, not one shared rejection")
    func admissionGuardsReportDistinctCauses() {
        // macos-agent#47: `manifest-rejected` covered the signature check, four
        // separate target guards and the rollback digest. A log line naming one
        // of six refusals is what the investigation actually needed.
        let expected: [(EndpointUpdateAdmissionRefusal, BrewMDMEndpointLogCause)] = [
            (.undecodable, .manifestUndecodable),
            (.trustRootUnknown, .trustRootUnknown),
            (.signatureMismatch, .signatureMismatch),
            (.expired, .manifestExpired),
            (.packageIdentifier, .packageIdentifierMismatch),
            (.developerTeam, .developerTeamMismatch),
            (.agentVersion, .agentVersionOutOfRange),
            (.macOSVersion, .macOSVersionOutOfRange),
            (.rollbackDirective, .rollbackDirectiveMismatch),
        ]
        var seen = Set<String>()
        for (refusal, cause) in expected {
            let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(
                error: EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: refusal
                )
            )
            #expect(diagnostic.stage == .admission)
            #expect(diagnostic.cause == cause)
            seen.insert(diagnostic.record.message)
        }
        #expect(seen.count == expected.count)
    }

    @Test("an admission failure with no classified refusal still reports the coarse rejection")
    func unclassifiedAdmissionFailureFallsBack() {
        // The classifier is a second, independent read. If it disagrees and finds
        // nothing wrong, say `manifest-rejected` rather than inventing a guard.
        let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(
            error: EndpointUpdateStagingStepFailure(
                step: .admission,
                underlying: EndpointUpdateStagingError.rejected
            )
        )
        #expect(diagnostic.stage == .admission)
        #expect(diagnostic.cause == .manifestRejected)
    }

    @Test("the record carries no secret, path, origin or manifest material")
    func recordIsClosedVocabularyOnly() {
        // Every reachable message must be built from the closed vocabulary. A
        // future case that interpolates a version, path or origin fails here.
        let permitted = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-= ")
        for stage in [
            BrewMDMEndpointLogStage.receiptDrain, .terminalReconcile, .session,
            .resolve, .staging, .download, .assessment, .acknowledgement,
        ] {
            let message = BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .endpointUpdatePollFailed,
                stage: stage,
                cause: .manifestRejected
            ).message
            #expect(message.unicodeScalars.allSatisfy { permitted.contains($0) })
            #expect(message.hasPrefix("event=endpoint-update-poll-failed stage="))
        }
    }

    @Test("the poll failure event is an error-level record so it is retained by default")
    func pollFailureIsErrorLevel() {
        // macOS does not persist debug or info records without explicit
        // configuration. A diagnostic nobody can read after the fact would
        // reproduce the exact problem this issue exists to fix.
        #expect(
            BrewMDMEndpointLogRecord(component: .daemon, event: .endpointUpdatePollFailed).level
                == .error
        )
    }

    @Test("attributable refusal classes project their exact wire failure")
    func projectsExactWireFailures() async {
        let manifestID = "00000000-0000-4000-8000-000000000001"
        let recorder = RefusalRecorder()
        let logger = EndpointLogRecorder()
        let cases: [(Error, EndpointUpdateFailureStageV1, EndpointUpdateFailureCauseV1)] = [
            (EndpointUpdateStagingError.rejected, .staging, .manifestRejected),
            (EndpointUpdateStagingError.expired, .staging, .manifestExpired),
            (EndpointUpdateStagingError.rollbackFloor, .staging, .rollbackFloor),
            (EndpointUpdateStagingError.persistence, .staging, .persistence),
            (EndpointUpdateStagingCompositionError.stagedPackageConflict, .staging, .stagedPackageConflict),
            (EndpointUpdateStagingCompositionError.receiptConflict, .staging, .receiptConflict),
            (EndpointUpdateStagingCompositionError.rollbackSourceAbsent, .staging, .rollbackSourceAbsent),
            (EndpointUpdatePackageDownloadError.transportFailed, .download, .transportFailure),
            (EndpointUpdatePackageDownloadError.unexpectedStatus(503), .download, .invalidResponse),
            (EndpointUpdatePackageDownloadError.rejected, .download, .packageRejected),
            (EndpointUpdatePackageAssessmentError.rejected, .assessment, .assessmentRejected),
            (EndpointUpdatePackageAssessmentError.persistence, .assessment, .persistence),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .undecodable
                ), .admission, .manifestUndecodable
            ),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .trustRootUnknown
                ), .admission, .trustRootUnknown
            ),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .signatureMismatch
                ), .admission, .signatureMismatch
            ),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .expired
                ), .admission, .manifestExpired
            ),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .packageIdentifier
                ), .admission, .packageIdentifierMismatch
            ),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .developerTeam
                ), .admission, .developerTeamMismatch
            ),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .agentVersion
                ), .admission, .agentVersionOutOfRange
            ),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .macOSVersion
                ), .admission, .macOSVersionOutOfRange
            ),
            (
                EndpointUpdateStagingStepFailure(
                    step: .admission,
                    underlying: EndpointUpdateStagingError.rejected,
                    refusal: .rollbackDirective
                ), .admission, .rollbackDirectiveMismatch
            ),
            (UnknownFailure(), .staging, .unclassified),
        ]

        for (error, stage, cause) in cases {
            let attributed = EndpointUpdateManifestAttributionError(manifestID: manifestID, underlying: error)
            let caught = BrewMDMEndpointUpdatePollStagedError(stage: .staging, underlying: attributed)
            let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(error: caught)
            #expect(diagnostic.wireFailure == EndpointUpdateFailureV1(stage: stage, cause: cause))
            await logAndReportSwallowedEndpointUpdateFailure(caught, logger: logger) {
                manifestID, stage, cause in
                await recorder.record(manifestID: manifestID, stage: stage, cause: cause)
            }
        }
        #expect(await recorder.reports() == cases.map {
            EndpointUpdateRefusalRequestV1(manifestId: manifestID, stage: $0.1, cause: $0.2)
        })
    }

    @Test("session resolve and cancelled failures have no attributable wire failure")
    func excludesUnreportableFailures() async {
        let recorder = RefusalRecorder()
        let logger = EndpointLogRecorder()
        let cases: [Error] = [
            BrewMDMEndpointUpdatePollStagedError(
                stage: .session,
                underlying: EndpointUpdateAuthenticationError.unauthorized
            ),
            BrewMDMEndpointUpdatePollStagedError(
                stage: .staging,
                underlying: EndpointUpdateStagingStepFailure(
                    step: .resolve,
                    underlying: EndpointUpdateDeliveryError.transportFailed
                )
            ),
            CancellationError(),
        ]

        for error in cases {
            let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(error: error)
            #expect(diagnostic.wireFailure == nil)
            await logAndReportSwallowedEndpointUpdateFailure(error, logger: logger) {
                manifestID, stage, cause in
                await recorder.record(manifestID: manifestID, stage: stage, cause: cause)
            }
        }
        #expect(await recorder.reports().isEmpty)
    }

    @Test("a failed report cannot mask the logged refusal cause")
    func failedReportCannotMaskLoggedCause() async {
        let logger = EndpointLogRecorder()
        let error = EndpointUpdateManifestAttributionError(
            manifestID: "00000000-0000-4000-8000-000000000001",
            underlying: EndpointUpdateStagingStepFailure(
                step: .admission,
                underlying: EndpointUpdateStagingError.rejected,
                refusal: .signatureMismatch
            )
        )

        let pollAfterSeconds = await logAndReportSwallowedEndpointUpdateFailure(
            error,
            logger: logger
        ) { _, _, _ in
            throw EndpointUpdateDeliveryError.transportFailed
        }

        #expect(logger.records == [
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .endpointUpdatePollFailed,
                stage: .admission,
                cause: .signatureMismatch
            )
        ])
        #expect(
            pollAfterSeconds
                == UInt64(EndpointUpdateRolloutLimitsV1.assignmentPollIntervalFloorSeconds)
        )
    }

    @Test("an attributable refusal posts its exact mapped stage and cause")
    func postsExactMappedRefusal() async {
        let recorder = RefusalRecorder()
        let logger = EndpointLogRecorder()
        let error = EndpointUpdateManifestAttributionError(
            manifestID: "00000000-0000-4000-8000-000000000001",
            underlying: EndpointUpdateStagingStepFailure(
                step: .admission,
                underlying: EndpointUpdateStagingError.rejected,
                refusal: .signatureMismatch
            )
        )

        await logAndReportSwallowedEndpointUpdateFailure(error, logger: logger) {
            manifestID, stage, cause in
            await recorder.record(manifestID: manifestID, stage: stage, cause: cause)
        }

        #expect(await recorder.reports() == [
            EndpointUpdateRefusalRequestV1(
                manifestId: "00000000-0000-4000-8000-000000000001",
                stage: .admission,
                cause: .signatureMismatch
            )
        ])
    }
}

private actor RefusalRecorder {
    private var stored: [EndpointUpdateRefusalRequestV1] = []

    func record(
        manifestID: String,
        stage: EndpointUpdateFailureStageV1,
        cause: EndpointUpdateFailureCauseV1
    ) {
        stored.append(EndpointUpdateRefusalRequestV1(
            manifestId: manifestID,
            stage: stage,
            cause: cause
        ))
    }

    func reports() -> [EndpointUpdateRefusalRequestV1] { stored }
}
