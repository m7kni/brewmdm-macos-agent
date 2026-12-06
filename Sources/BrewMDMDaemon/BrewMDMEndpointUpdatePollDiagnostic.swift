import BrewMDMEndpointUpdate
import BrewMDMLogging
import BrewMDMProtocol
import Foundation

/// Carries the phase a failure was thrown from up to the single catch that
/// swallows it. Error types alone cannot say this: `persistence` arises from the
/// receipt drain and from the staged read, and both look identical by the time
/// they reach the poll loop.
struct BrewMDMEndpointUpdatePollStagedError: Error {
    let stage: BrewMDMEndpointLogStage
    let underlying: Error
}

/// Attributes a swallowed endpoint-update poll failure to a stage and a closed,
/// non-secret cause.
///
/// The poll loop is fail-closed by design and must stay that way, but until
/// macos-agent#39 it was also SILENT: every rejection reason -- signature,
/// compatibility, expiry, rollback floor, transport, assessment, persistence --
/// produced exactly the observable behaviour of a healthy endpoint with no
/// update available. A deterministic, reproducible rejection was
/// indistinguishable from nothing to do.
///
/// The mapping is total. Nothing here carries a manifest body, signature,
/// credential, origin, path or version string -- only closed vocabulary from
/// `BrewMDMEndpointLogCause`, plus an HTTP status code where the transport
/// supplied one.
struct BrewMDMEndpointUpdatePollDiagnostic: Equatable, Sendable {
    let stage: BrewMDMEndpointLogStage
    let cause: BrewMDMEndpointLogCause
    /// Present when the resolved assignment named a manifest. Unlike `digest`,
    /// this is the UUID required by the refusal-report request.
    let manifestID: String?
    /// Present only where the refusal supplied one -- a digest of a document
    /// the server has already published under the same value.
    let digest: String?

    /// - Parameter stage: fallback for an error that reaches the poll loop
    ///   unattributed. Precision increases inwards: the daemon phase wrapper
    ///   supplies a stage, and an `EndpointUpdateStagingStepFailure` from inside
    ///   the staging composition overrides it with the exact call, which is the
    ///   only thing that separates the several sites throwing `rejected`.
    init(error: Error, stage: BrewMDMEndpointLogStage = .staging) {
        var stage = stage
        var error = error
        if let staged = error as? BrewMDMEndpointUpdatePollStagedError {
            stage = staged.stage
            error = staged.underlying
        }
        manifestID = (error as? EndpointUpdateManifestAttributionError)?.manifestID
        if let attributed = error as? EndpointUpdateManifestAttributionError {
            error = attributed.underlying
        }
        // The staging composition attributes its own steps. They are strictly
        // more precise than the phase wrapper, because several of them throw the
        // same error type: `rejected` comes from the staged read, from admission
        // and from revalidation, and only the step tells them apart.
        var refusal: EndpointUpdateAdmissionRefusal?
        digest = (error as? EndpointUpdateStagingStepFailure)?.manifestDigest
        if let step = error as? EndpointUpdateStagingStepFailure {
            refusal = step.refusal
            stage = switch step.step {
            case .receiptDrain: .receiptDrain
            case .resolve: .resolve
            case .stagedRead: .stagedRead
            case .receiptRead: .receiptRead
            case .admission: .admission
            case .download: .download
            case .assessment: .assessment
            case .stageWrite: .stageWrite
            case .acknowledgement: .acknowledgement
            case .rollbackAuthorization: .rollbackAuthorization
            }
            error = step.underlying
        }
        // An admission refusal names its guard; that is strictly better than
        // `manifest-rejected`, which covers four of them.
        if let refusal {
            self.stage = stage
            cause = switch refusal {
            case .undecodable: .manifestUndecodable
            case .trustRootUnknown: .trustRootUnknown
            case .signatureMismatch: .signatureMismatch
            case .expired: .manifestExpired
            case .packageIdentifier: .packageIdentifierMismatch
            case .developerTeam: .developerTeamMismatch
            case .agentVersion: .agentVersionOutOfRange
            case .macOSVersion: .macOSVersionOutOfRange
            case .rollbackDirective: .rollbackDirectiveMismatch
            }
            return
        }
        switch error {
        case let error as EndpointUpdateStagingError:
            self.stage = stage
            cause = switch error {
            case .rejected: .manifestRejected
            case .expired: .manifestExpired
            case .rollbackFloor: .rollbackFloor
            case .persistence: .persistence
            }
        case let error as EndpointUpdateStagingCompositionError:
            self.stage = stage
            cause = switch error {
            case .stagedPackageConflict: .stagedPackageConflict
            case .receiptConflict: .receiptConflict
            case .rollbackSourceAbsent: .rollbackSourceAbsent
            }
        case let error as EndpointUpdateStoreError:
            self.stage = stage
            cause = switch error {
            case .persistence: .persistence
            }
        case let error as EndpointUpdateReceiptJournalError:
            self.stage = stage
            cause = switch error {
            case .invalidManifestID: .invalidManifestIdentifier
            case .conflict: .receiptConflict
            case .persistence: .persistence
            }
        case let error as EndpointUpdatePackageDownloadError:
            // downloadAndStage is not step-wrapped, so its error type is what
            // places it.
            self.stage = .download
            cause = switch error {
            case .transportFailed: .transportFailure
            case .cancelled: .cancelled
            case .unexpectedStatus(let code): BrewMDMEndpointLogCause(httpStatusCode: code) ?? .invalidResponse
            case .unexpectedHeaders: .invalidResponse
            case .rejected: .packageRejected
            case .persistence: .persistence
            }
        case let error as EndpointUpdatePackageAssessmentError:
            self.stage = .assessment
            cause = switch error {
            case .rejected: .assessmentRejected
            case .persistence: .persistence
            }
        case let error as EndpointUpdateDeliveryError:
            self.stage = stage
            cause = switch error {
            case .invalidRequest: .invalidRequest
            case .transportFailed: .transportFailure
            case .cancelled: .cancelled
            case .unexpectedStatus(let code): BrewMDMEndpointLogCause(httpStatusCode: code) ?? .invalidResponse
            case .unexpectedHeaders: .invalidResponse
            case .resolveContentTypeMismatch: .resolveContentTypeMismatch
            case .resolveContentEncodingPresent: .resolveContentEncodingPresent
            case .resolveCacheControlMismatch: .resolveCacheControlMismatch
            case .strictDecodeFailed: stage == .resolve ? .resolveWireContract : .invalidResponse
            }
        case is EndpointUpdateAuthenticationError:
            self.stage = .session
            cause = .sessionUnavailable
        case is CancellationError:
            self.stage = stage
            cause = .cancelled
        default:
            self.stage = stage
            cause = .unclassified
        }
    }

    var record: BrewMDMEndpointLogRecord {
        BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .endpointUpdatePollFailed,
            stage: stage,
            cause: cause,
            digest: digest
        )
    }

    var wireFailure: EndpointUpdateFailureV1? {
        guard manifestID != nil,
              stage != .session,
              stage != .resolve,
              cause != .cancelled,
              let stage = EndpointUpdateFailureStageV1(rawValue: stage.rawValue)
        else {
            return nil
        }
        let cause: EndpointUpdateFailureCauseV1 = switch cause {
        case .manifestUndecodable: .manifestUndecodable
        case .trustRootUnknown: .trustRootUnknown
        case .signatureMismatch: .signatureMismatch
        case .packageIdentifierMismatch: .packageIdentifierMismatch
        case .developerTeamMismatch: .developerTeamMismatch
        case .agentVersionOutOfRange: .agentVersionOutOfRange
        case .macOSVersionOutOfRange: .macOSVersionOutOfRange
        case .manifestExpired: .manifestExpired
        case .rollbackDirectiveMismatch: .rollbackDirectiveMismatch
        case .manifestRejected: .manifestRejected
        case .rollbackFloor: .rollbackFloor
        case .rollbackSourceAbsent: .rollbackSourceAbsent
        case .packageRejected: .packageRejected
        case .assessmentRejected: .assessmentRejected
        case .stagedPackageConflict: .stagedPackageConflict
        case .receiptConflict: .receiptConflict
        case .invalidManifestIdentifier: .invalidManifestIdentifier
        case .persistence: .persistence
        case .transportFailure: .transportFailure
        case .invalidResponse, .httpStatus, .resolveContentTypeMismatch, .resolveContentEncodingPresent,
             .resolveCacheControlMismatch, .resolveWireContract: .invalidResponse
        case .invalidRequest: .invalidRequest
        case .unclassified: .unclassified
        default: .unclassified
        }
        return EndpointUpdateFailureV1(stage: stage, cause: cause)
    }
}
