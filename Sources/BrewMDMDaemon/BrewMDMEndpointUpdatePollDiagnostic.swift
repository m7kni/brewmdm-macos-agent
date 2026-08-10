import BrewMDMEndpointUpdate
import BrewMDMLogging
import Foundation

/// Attributes a swallowed endpoint-update poll failure to a stage and a closed,
/// non-secret cause.
///
/// The poll loop is fail-closed by design and must stay that way, but until
/// macos-agent#39 it was also SILENT: every rejection reason -- signature,
/// compatibility, expiry, rollback floor, transport, assessment, persistence --
/// produced exactly the observable behaviour of a healthy endpoint with no
/// update available. A deterministic, reproducible rejection was
/// indistinguishable from nothing to do, and diagnosing one cost a server-side
/// log audit and hours of elimination.
///
/// The mapping is total. Nothing here carries a manifest body, signature,
/// credential, origin, path or version string -- only closed vocabulary from
/// `BrewMDMEndpointLogCause`, plus an HTTP status code where the transport
/// supplied one.
/// Carries the phase a failure was thrown from up to the single catch that
/// swallows it. Error types alone cannot say this: `persistence` arises from the
/// receipt drain and from the staged read, and both look identical by the time
/// they reach the poll loop.
struct BrewMDMEndpointUpdatePollStagedError: Error {
    let stage: BrewMDMEndpointLogStage
    let underlying: Error
}

struct BrewMDMEndpointUpdatePollDiagnostic: Equatable, Sendable {
    let stage: BrewMDMEndpointLogStage
    let cause: BrewMDMEndpointLogCause

    /// - Parameter stage: fallback for an error that reaches the poll loop
    ///   unattributed. A `BrewMDMEndpointUpdatePollStagedError` supplies its own,
    ///   and error types that are themselves stage-specific override both, so a
    ///   download failure surfacing inside the staging phase still reads
    ///   `stage=download`.
    init(error: Error, stage: BrewMDMEndpointLogStage = .staging) {
        var stage = stage
        var error = error
        if let staged = error as? BrewMDMEndpointUpdatePollStagedError {
            stage = staged.stage
            error = staged.underlying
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
            self.stage = .staging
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
            self.stage = stage == .resolve ? .acknowledgement : stage
            cause = switch error {
            case .invalidManifestID: .invalidManifestIdentifier
            case .conflict: .receiptConflict
            case .persistence: .persistence
            }
        case let error as EndpointUpdatePackageDownloadError:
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
            case .strictDecodeFailed: .invalidResponse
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
            cause: cause
        )
    }
}
