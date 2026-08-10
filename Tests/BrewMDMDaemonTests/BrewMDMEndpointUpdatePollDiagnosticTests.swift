import BrewMDMEndpointUpdate
import BrewMDMLogging
import Foundation
import Testing
@testable import BrewMDMDaemon

@Suite("Endpoint update poll diagnostics")
struct BrewMDMEndpointUpdatePollDiagnosticTests {
    private struct UnknownFailure: Error {}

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
            (EndpointUpdateDeliveryError.strictDecodeFailed, .resolve, .resolve, .invalidResponse),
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
}
