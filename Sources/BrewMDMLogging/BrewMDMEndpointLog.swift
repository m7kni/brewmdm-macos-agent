import Foundation
import OSLog

package enum BrewMDMEndpointLogComponent: String, Equatable, Sendable {
    case daemon
    case containment
    case rootHelper = "root-helper"
}

package enum BrewMDMEndpointLogLevel: Equatable, Sendable {
    case debug
    case info
    case error
}

package enum BrewMDMEndpointLogEvent: String, Equatable, Sendable {
    case daemonStarted = "daemon-started"
    case enrollmentAttempt = "enrollment-attempt"
    case enrollmentChallengePresented = "enrollment-challenge-presented"
    case sessionEstablished = "session-established"
    case sessionRetryScheduled = "session-retry-scheduled"
    case enrollmentRefused = "enrollment-refused"
    case policyReconciliationAttempt = "policy-reconciliation-attempt"
    case policyConverged = "policy-converged"
    case policyReconciliationRefused = "policy-reconciliation-refused"
    case convergenceBlocked = "convergence-blocked"
    case inventoryCollectionTriggered = "inventory-collection-triggered"
    case inventoryCollectionFailed = "inventory-collection-failed"
    case inventoryPublished = "inventory-published"
    case inventoryPublicationFailed = "inventory-publication-failed"
    case operationOfferWebSocketReceived = "operation-offer-websocket-received"
    case operationOfferLongPollReceived = "operation-offer-long-poll-received"
    case operationOfferLongPollFallback = "operation-offer-long-poll-fallback"
    case operationStarted = "operation-started"
    case operationTerminal = "operation-terminal"
    case catalogueQuerySucceeded = "catalogue-query-succeeded"
    case catalogueQueryFailed = "catalogue-query-failed"
    case catalogueRequestSucceeded = "catalogue-request-succeeded"
    case catalogueRequestFailed = "catalogue-request-failed"
    case selfInstallRequestSucceeded = "self-install-request-succeeded"
    case selfInstallRequestFailed = "self-install-request-failed"
    case containmentStarted = "containment-started"
    case containmentTerminal = "containment-terminal"
    case rootHelperStarted = "root-helper-started"
    case rootHelperRequestCompleted = "root-helper-request-completed"
    case rootHelperRequestRefused = "root-helper-request-refused"

    fileprivate var level: BrewMDMEndpointLogLevel {
        switch self {
        case .enrollmentAttempt, .sessionRetryScheduled, .policyReconciliationAttempt,
             .catalogueQuerySucceeded,
             .rootHelperRequestCompleted:
            .debug
        case .enrollmentRefused, .policyReconciliationRefused, .convergenceBlocked,
             .inventoryCollectionFailed, .inventoryPublicationFailed,
             .catalogueQueryFailed, .catalogueRequestFailed,
             .selfInstallRequestFailed,
             .rootHelperRequestRefused:
            .error
        case .daemonStarted, .enrollmentChallengePresented, .sessionEstablished,
             .policyConverged, .inventoryCollectionTriggered, .inventoryPublished,
             .operationOfferWebSocketReceived, .operationOfferLongPollReceived,
             .operationOfferLongPollFallback, .operationStarted, .operationTerminal,
             .catalogueRequestSucceeded, .selfInstallRequestSucceeded,
             .containmentStarted, .containmentTerminal, .rootHelperStarted:
            .info
        }
    }
}

package enum BrewMDMEndpointLogCause: Equatable, Sendable {
    case concurrentRun
    case bindingConflict
    case keyUnavailable
    case enrollmentFailed
    case enrollmentInvalidInput
    case enrollmentTerminal
    case enrollmentRetryablePreapproval
    case enrollmentRetryableCompletion
    case enrollmentPreapprovalOutcomeUnknown
    case enrollmentConcurrentAction
    case sessionUnavailable
    case sessionTransient
    case sessionPersistent
    case sessionTerminal
    case unavailable
    case cancelled
    case policyTrustUnavailable
    case policyAuthorityChanged
    case stateUnavailable
    case responseRejected
    case inventoryInvalidReport
    case inventoryRequestTooLarge
    case inventoryTerminal
    case inventoryUnavailable
    case inventoryCancelled
    case invalidCatalogueFormulaIdentities
    case inventoryCommandFailed
    case formulaMetadataCommandFailed
    case outdatedCommandFailed
    case versionCommandFailed
    case invalidInventorySource
    case invalidVersionOutput
    case invalidSnapshot
    case denied
    case conflict
    case rateLimited
    case transportFailure
    case invalidResponse
    case invalidRequest
    case invalidOrigin
    case requestTooLarge
    case responseTooLarge
    case custodyUnavailable
    case signingFailed
    case httpStatus(UInt16)

    package init?(httpStatusCode: Int) {
        guard (100 ... 599).contains(httpStatusCode),
              let status = UInt16(exactly: httpStatusCode)
        else {
            return nil
        }
        self = .httpStatus(status)
    }

    fileprivate var value: String {
        switch self {
        case .concurrentRun: "concurrent-run"
        case .bindingConflict: "binding-conflict"
        case .keyUnavailable: "key-unavailable"
        case .enrollmentFailed: "enrollment-failed"
        case .enrollmentInvalidInput: "enrollment-invalid-input"
        case .enrollmentTerminal: "enrollment-terminal"
        case .enrollmentRetryablePreapproval: "enrollment-retryable-preapproval"
        case .enrollmentRetryableCompletion: "enrollment-retryable-completion"
        case .enrollmentPreapprovalOutcomeUnknown: "enrollment-preapproval-outcome-unknown"
        case .enrollmentConcurrentAction: "enrollment-concurrent-action"
        case .sessionUnavailable: "session-unavailable"
        case .sessionTransient: "session-transient"
        case .sessionPersistent: "session-persistent"
        case .sessionTerminal: "session-terminal"
        case .unavailable: "unavailable"
        case .cancelled: "cancelled"
        case .policyTrustUnavailable: "policy-trust-unavailable"
        case .policyAuthorityChanged: "policy-authority-changed"
        case .stateUnavailable: "state-unavailable"
        case .responseRejected: "response-rejected"
        case .inventoryInvalidReport: "invalid-report"
        case .inventoryRequestTooLarge: "request-too-large"
        case .inventoryTerminal: "terminal"
        case .inventoryUnavailable: "unavailable"
        case .inventoryCancelled: "cancelled"
        case .invalidCatalogueFormulaIdentities: "invalid-catalogue-formula-identities"
        case .inventoryCommandFailed: "inventory-command-failed"
        case .formulaMetadataCommandFailed: "formula-metadata-command-failed"
        case .outdatedCommandFailed: "outdated-command-failed"
        case .versionCommandFailed: "version-command-failed"
        case .invalidInventorySource: "invalid-inventory-source"
        case .invalidVersionOutput: "invalid-version-output"
        case .invalidSnapshot: "invalid-snapshot"
        case .denied: "denied"
        case .conflict: "conflict"
        case .rateLimited: "rate-limited"
        case .transportFailure: "transport-failure"
        case .invalidResponse: "invalid-response"
        case .invalidRequest: "invalid-request"
        case .invalidOrigin: "invalid-origin"
        case .requestTooLarge: "request-too-large"
        case .responseTooLarge: "response-too-large"
        case .custodyUnavailable: "custody-unavailable"
        case .signingFailed: "signing-failed"
        case .httpStatus(let status): "http-\(status)"
        }
    }
}

package enum BrewMDMEndpointLogDisposition: String, Equatable, Sendable {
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

package struct BrewMDMEndpointLogRecord: Equatable, Sendable {
    package let component: BrewMDMEndpointLogComponent
    package let event: BrewMDMEndpointLogEvent
    package let cause: BrewMDMEndpointLogCause?
    package let disposition: BrewMDMEndpointLogDisposition?

    package init(
        component: BrewMDMEndpointLogComponent,
        event: BrewMDMEndpointLogEvent,
        cause: BrewMDMEndpointLogCause? = nil,
        disposition: BrewMDMEndpointLogDisposition? = nil
    ) {
        self.component = component
        self.event = event
        self.cause = cause
        self.disposition = disposition
    }

    package var level: BrewMDMEndpointLogLevel { event.level }

    package var message: String {
        var fields = ["event=\(event.rawValue)"]
        if let cause { fields.append("cause=\(cause.value)") }
        if let disposition { fields.append("disposition=\(disposition.rawValue)") }
        return fields.joined(separator: " ")
    }
}

package protocol BrewMDMEndpointLogging: Sendable {
    func record(_ record: BrewMDMEndpointLogRecord)
}

package struct BrewMDMSystemEndpointLogger: BrewMDMEndpointLogging, Sendable {
    package init() {}

    package func record(_ record: BrewMDMEndpointLogRecord) {
        let logger = Logger(subsystem: "uk.brewmdm", category: record.component.rawValue)
        switch record.level {
        case .debug:
            logger.debug("\(record.message, privacy: .public)")
        case .info:
            logger.info("\(record.message, privacy: .public)")
        case .error:
            logger.error("\(record.message, privacy: .public)")
        }
    }
}

package struct BrewMDMDiscardingEndpointLogger: BrewMDMEndpointLogging, Sendable {
    package init() {}
    package func record(_: BrewMDMEndpointLogRecord) {}
}
