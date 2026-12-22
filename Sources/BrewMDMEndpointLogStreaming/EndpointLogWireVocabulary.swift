import BrewMDMLogging
import BrewMDMProtocol

// The closed record vocabulary of the pinned protocol's endpoint-log batch
// schema. The device origin checks every streamed record against it and
// refuses the whole batch for a single value outside it, so the stream
// projects each local record onto this vocabulary before persisting it.
// `EndpointLogWireVocabularyTests` compares these lists with the pinned schema.

package enum EndpointLogWireEvent: String, CaseIterable, Sendable {
    // debug
    case enrollmentAttempt = "enrollment-attempt"
    case sessionRetryScheduled = "session-retry-scheduled"
    case policyReconciliationAttempt = "policy-reconciliation-attempt"
    case catalogueQuerySucceeded = "catalogue-query-succeeded"
    case rootHelperRequestCompleted = "root-helper-request-completed"
    // info
    case daemonStarted = "daemon-started"
    case enrollmentChallengePresented = "enrollment-challenge-presented"
    case sessionEstablished = "session-established"
    case policyConverged = "policy-converged"
    case inventoryCollectionTriggered = "inventory-collection-triggered"
    case inventoryPublished = "inventory-published"
    case operationOfferWebSocketReceived = "operation-offer-websocket-received"
    case operationOfferLongPollReceived = "operation-offer-long-poll-received"
    case operationOfferLongPollFallback = "operation-offer-long-poll-fallback"
    case operationStarted = "operation-started"
    case operationTerminal = "operation-terminal"
    case catalogueRequestSucceeded = "catalogue-request-succeeded"
    case selfInstallRequestSucceeded = "self-install-request-succeeded"
    case containmentStarted = "containment-started"
    case containmentTerminal = "containment-terminal"
    case rootHelperStarted = "root-helper-started"
    case deviceIdentityKeyRecovered = "device-identity-key-recovered"
    case endpointUpdateTrustLineage = "endpoint-update-trust-lineage"
    case compiledProtocolRevision = "compiled-protocol-revision"
    case enrollmentIdentityProvider = "enrollment-identity-provider"
    case policyTrustRoots = "policy-trust-roots"
    case endpointUpdateAssessor = "endpoint-update-assessor"
    case endpointUpdateTarget = "endpoint-update-target"
    // error
    case enrollmentRefused = "enrollment-refused"
    case policyReconciliationRefused = "policy-reconciliation-refused"
    case convergenceBlocked = "convergence-blocked"
    case inventoryCollectionFailed = "inventory-collection-failed"
    case inventoryPublicationFailed = "inventory-publication-failed"
    case dependencyEdgesPublicationFailed = "dependency-edges-publication-failed"
    case customAttributePublicationFailed = "custom-attribute-publication-failed"
    case catalogueQueryFailed = "catalogue-query-failed"
    case catalogueRequestFailed = "catalogue-request-failed"
    case selfInstallRequestFailed = "self-install-request-failed"
    case rootHelperRequestRefused = "root-helper-request-refused"
    case endpointUpdatePollFailed = "endpoint-update-poll-failed"

    package var level: BrewMDMEndpointLogLevel {
        switch self {
        case .enrollmentAttempt, .sessionRetryScheduled, .policyReconciliationAttempt, .catalogueQuerySucceeded, .rootHelperRequestCompleted:
            .debug
        case .enrollmentRefused,
             .policyReconciliationRefused,
             .convergenceBlocked,
             .inventoryCollectionFailed,
             .inventoryPublicationFailed,
             .dependencyEdgesPublicationFailed,
             .customAttributePublicationFailed,
             .catalogueQueryFailed,
             .catalogueRequestFailed,
             .selfInstallRequestFailed,
             .rootHelperRequestRefused,
             .endpointUpdatePollFailed:
            .error
        default:
            .info
        }
    }
}

package enum EndpointLogWireStage: String, CaseIterable, Sendable {
    case receiptDrain = "receipt-drain"
    case terminalReconcile = "terminal-reconcile"
    case session
    case resolve
    case staging
    case stagedRead = "staged-read"
    case receiptRead = "receipt-read"
    case admission
    case download
    case assessment
    case stageWrite = "stage-write"
    case acknowledgement
    case rollbackAuthorization = "rollback-authorization"
}

package enum EndpointLogWireCause: String, CaseIterable, Sendable {
    case concurrentRun = "concurrent-run"
    case bindingConflict = "binding-conflict"
    case keyUnavailable = "key-unavailable"
    case enrollmentFailed = "enrollment-failed"
    case enrollmentInvalidInput = "enrollment-invalid-input"
    case enrollmentTerminal = "enrollment-terminal"
    case enrollmentRetryablePreapproval = "enrollment-retryable-preapproval"
    case enrollmentRetryableCompletion = "enrollment-retryable-completion"
    case enrollmentPreapprovalOutcomeUnknown = "enrollment-preapproval-outcome-unknown"
    case enrollmentConcurrentAction = "enrollment-concurrent-action"
    case sessionUnavailable = "session-unavailable"
    case sessionTransient = "session-transient"
    case sessionPersistent = "session-persistent"
    case sessionTerminal = "session-terminal"
    case unavailable
    case cancelled
    case policyTrustUnavailable = "policy-trust-unavailable"
    case policyAuthorityChanged = "policy-authority-changed"
    case stateUnavailable = "state-unavailable"
    case responseRejected = "response-rejected"
    case invalidReport = "invalid-report"
    case requestTooLarge = "request-too-large"
    case terminal
    case invalidCatalogueFormulaIdentities = "invalid-catalogue-formula-identities"
    case inventoryCommandFailed = "inventory-command-failed"
    case formulaMetadataCommandFailed = "formula-metadata-command-failed"
    case outdatedCommandFailed = "outdated-command-failed"
    case versionCommandFailed = "version-command-failed"
    case invalidInventorySource = "invalid-inventory-source"
    case invalidVersionOutput = "invalid-version-output"
    case invalidSnapshot = "invalid-snapshot"
    case denied
    case conflict
    case rateLimited = "rate-limited"
    case transportFailure = "transport-failure"
    case invalidResponse = "invalid-response"
    case invalidRequest = "invalid-request"
    case invalidOrigin = "invalid-origin"
    case responseTooLarge = "response-too-large"
    case custodyUnavailable = "custody-unavailable"
    case signingFailed = "signing-failed"
    case deviceIdentityACLRefused = "device-identity-acl-refused"
    case persistence
    case manifestRejected = "manifest-rejected"
    case manifestExpired = "manifest-expired"
    case rollbackFloor = "rollback-floor"
    case packageRejected = "package-rejected"
    case assessmentRejected = "assessment-rejected"
    case stagedPackageConflict = "staged-package-conflict"
    case receiptConflict = "receipt-conflict"
    case rollbackSourceAbsent = "rollback-source-absent"
    case invalidManifestIdentifier = "invalid-manifest-identifier"
    case manifestUndecodable = "manifest-undecodable"
    case trustRootUnknown = "trust-root-unknown"
    case signatureMismatch = "signature-mismatch"
    case packageIdentifierMismatch = "package-identifier-mismatch"
    case developerTeamMismatch = "developer-team-mismatch"
    case agentVersionOutOfRange = "agent-version-out-of-range"
    case macOSVersionOutOfRange = "macos-version-out-of-range"
    case rollbackDirectiveMismatch = "rollback-directive-mismatch"
    case unclassified
}

package enum EndpointLogWireDisposition: String, CaseIterable, Sendable {
    case succeeded
    case failed
    case cancelled
    case expired
    case denied
    case completed
    case prelaunchFailed = "prelaunch-failed"
    case postStartFailed = "post-start-failed"
    case reportPending = "report-pending"
    case resultPending = "result-pending"
    case targetDenied = "target-denied"
    case predictedMemberDenied = "predicted-member-denied"
    case executedContained = "executed-contained"
    case executedWithAdmittedDivergence = "executed-with-admitted-divergence"
    case policyUnavailableOrCorrupt = "policy-unavailable-or-corrupt"
    case predictionUnavailableOrAmbiguous = "prediction-unavailable-or-ambiguous"
    case preStateChanged = "pre-state-changed"
    case executionFailedContained = "execution-failed-contained"
    case containmentBreach = "containment-breach"
    case containmentUnknown = "containment-unknown"
    case available
    case stateUnavailable = "state-unavailable"
    case requiredCaskInstallUnavailable = "required-cask-install-unavailable"
    case operationFailedClosed = "operation-failed-closed"
}

/// A local record as the device origin may receive it.
///
/// Local logs keep finer causes and stages than the protocol lists. Here a
/// stage outside the vocabulary is left out, a cause is mapped to the protocol
/// cause that is true of it, and a record whose event the protocol does not
/// list, or lists at another severity, has no projection: the outbox counts it
/// as a `record-invalid` loss instead of sending a batch the origin refuses.
/// The command travels only with a qualified local outcome. Unqualified
/// command tags stay in device diagnostics; the legacy wire record is unchanged.
package struct EndpointLogWireRecord: Equatable, Sendable {
    package let component: BrewMDMEndpointLogComponent
    package let event: EndpointLogWireEvent
    package let stage: EndpointLogWireStage?
    package let cause: String?
    package let disposition: EndpointLogWireDisposition?
    package let localCommandKind: EndpointLogLocalCommandKindV1?

    package init?(_ record: BrewMDMEndpointLogRecord) {
        guard let event = EndpointLogWireEvent(rawValue: record.event.rawValue),
              event.level == record.level
        else { return nil }
        component = record.component
        self.event = event
        stage = record.stage.flatMap { EndpointLogWireStage(rawValue: $0.rawValue) }
        // The protocol lists no cause for "no policy assigned". Sending
        // `unclassified` would report a healthy device as a finding, so the
        // cause stays in the local log and the event travels without one.
        cause = record.cause == .noPolicyAssigned ? nil : record.cause.map(endpointLogWireCause)
        disposition = record.disposition.flatMap { EndpointLogWireDisposition(rawValue: $0.rawValue) }
        localCommandKind = Self.qualifiedLocalCommand(in: record)
    }

    package static func qualifiedLocalCommand(in record: BrewMDMEndpointLogRecord) -> EndpointLogLocalCommandKindV1? {
        // Qualify the source, not the projection: dropping an unsupported
        // stage must not make a diagnostic record into an audit outcome.
        guard record.component == .containment, record.event == .containmentTerminal,
              record.cause == nil, let disposition = record.disposition,
              let command = record.localCommand,
              let kind = EndpointLogLocalCommandKindV1(rawValue: command.rawValue)
        else { return nil }

        if disposition == .denied { return record.stage == .admission ? kind : nil }
        guard record.stage == nil else { return nil }
        switch disposition {
        case .completed:
            return kind == .upgradeAll ? kind : nil
        case .reportPending, .policyUnavailableOrCorrupt, .targetDenied,
             .predictionUnavailableOrAmbiguous, .predictedMemberDenied, .preStateChanged,
             .executedContained, .executedWithAdmittedDivergence, .executionFailedContained,
             .containmentBreach, .containmentUnknown:
            return kind
        default:
            return nil
        }
    }
}

/// Maps every local cause to a value the pinned schema accepts. The switch has
/// no default: a new local cause must say what the device origin receives.
package func endpointLogWireCause(_ cause: BrewMDMEndpointLogCause) -> String {
    if case .httpStatus(let status) = cause {
        // The schema's one patterned cause: http-100 to http-599.
        return (100 ... 599).contains(status) ? cause.value : EndpointLogWireCause.unclassified.rawValue
    }
    let wire: EndpointLogWireCause = switch cause {
    case .httpStatus: .unclassified // answered above
    // Which resolve guard refused stays in the local log until the protocol
    // lists it; the device origin still receives the resolve stage.
    case .resolveContentTypeMismatch, .resolveContentEncodingPresent,
         .resolveCacheControlMismatch, .resolveWireContract:
        .invalidResponse
    case .invalidDependencyReport: .invalidReport
    case .dependencyPackageLimitExceeded: .requestTooLarge
    case .dependencyCommandFailed: .inventoryCommandFailed
    case .invalidDependencyOutput, .invalidInventorySourceDiagnostic: .invalidInventorySource
    case .enrollmentActiveNameConflict: .enrollmentFailed
        case .enrollmentSplitOriginClaimNotFound: .enrollmentTerminal
    case .dependencyCollectionFailed, .unsupportedRecoveryVersion,
         .noPolicyAssigned: .unclassified
    case .concurrentRun, .bindingConflict, .keyUnavailable,
         .enrollmentFailed, .enrollmentInvalidInput, .enrollmentTerminal,
         .enrollmentRetryablePreapproval, .enrollmentRetryableCompletion, .enrollmentPreapprovalOutcomeUnknown,
         .enrollmentConcurrentAction, .sessionUnavailable, .sessionTransient,
         .sessionPersistent, .sessionTerminal, .unavailable,
         .cancelled, .policyTrustUnavailable, .policyAuthorityChanged,
         .stateUnavailable, .responseRejected, .inventoryInvalidReport,
         .inventoryRequestTooLarge, .inventoryTerminal, .inventoryUnavailable,
         .inventoryCancelled, .invalidCatalogueFormulaIdentities, .inventoryCommandFailed,
         .formulaMetadataCommandFailed, .outdatedCommandFailed, .versionCommandFailed,
         .invalidInventorySource, .invalidVersionOutput, .invalidSnapshot,
         .denied, .conflict, .rateLimited,
         .transportFailure, .invalidResponse, .invalidRequest,
         .invalidOrigin, .requestTooLarge, .responseTooLarge,
         .custodyUnavailable, .signingFailed, .deviceIdentityACLRefused,
         .persistence, .manifestRejected, .manifestExpired,
         .rollbackFloor, .packageRejected, .assessmentRejected,
         .stagedPackageConflict, .receiptConflict, .rollbackSourceAbsent,
         .invalidManifestIdentifier, .manifestUndecodable, .trustRootUnknown,
         .signatureMismatch, .packageIdentifierMismatch, .developerTeamMismatch,
         .agentVersionOutOfRange, .macOSVersionOutOfRange, .rollbackDirectiveMismatch,
         .unclassified:
        EndpointLogWireCause(rawValue: cause.value) ?? .unclassified
    }
    return wire.rawValue
}
