import BrewMDMBuild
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

package enum BrewMDMEndpointLogErrorType: String, Equatable, Sendable {
    case posix
    case identityCustodyUnavailable = "identity-custody-unavailable"
    case identitySigningFailed = "identity-signing-failed"
    case keychainSigningProbe = "keychain-signing-probe"
    case prepareBinding = "prepare-binding"
    case prepareBindingAbsent = "prepare-binding-absent"
    case prepareBindingConflict = "prepare-binding-conflict"
    case prepareBindingCorrupt = "prepare-binding-corrupt"
    case prepareBindingUnsafeRecord = "prepare-binding-unsafe-record"
    case prepareBindingPersistence = "prepare-binding-persistence"
    case enrollmentResponseTrust = "enrollment-response-trust"
    case rootHelperConnectionUnavailable = "root-helper-connection-unavailable"
    case rootHelperReplyMismatch = "root-helper-reply-mismatch"
    case rootHelperInvalidReply = "root-helper-invalid-reply"
    case unclassified

    package init(error: any Error) {
        self = error is POSIXError ? .posix : .unclassified
    }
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
    case dependencyEdgesPublicationFailed = "dependency-edges-publication-failed"
    case customAttributePublicationFailed = "custom-attribute-publication-failed"
    case operationOfferWebSocketReceived = "operation-offer-websocket-received"
    case operationOfferLongPollReceived = "operation-offer-long-poll-received"
    case operationOfferLongPollFallback = "operation-offer-long-poll-fallback"
    case operationStarted = "operation-started"
    case operationTerminal = "operation-terminal"
    case operationRecoveryRefused = "operation-recovery-refused"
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
    case deviceIdentityKeyRecovered = "device-identity-key-recovered"
    case endpointUpdatePollFailed = "endpoint-update-poll-failed"
    case endpointUpdateTrustLineage = "endpoint-update-trust-lineage"
    case compiledProtocolRevision = "compiled-protocol-revision"
    case enrollmentIdentityProvider = "enrollment-identity-provider"
    case policyTrustRoots = "policy-trust-roots"
    case endpointUpdateAssessor = "endpoint-update-assessor"
    case endpointUpdateTarget = "endpoint-update-target"
    case commandObservationSocketBindFailed = "command-observation-socket-bind-failed"

    fileprivate var level: BrewMDMEndpointLogLevel {
        switch self {
        case .enrollmentAttempt, .sessionRetryScheduled, .policyReconciliationAttempt,
             .catalogueQuerySucceeded,
             .rootHelperRequestCompleted:
            .debug
        case .operationRecoveryRefused, .enrollmentRefused, .policyReconciliationRefused, .convergenceBlocked,
             .inventoryCollectionFailed, .inventoryPublicationFailed,
             .dependencyEdgesPublicationFailed, .customAttributePublicationFailed,
             .catalogueQueryFailed, .catalogueRequestFailed,
             .selfInstallRequestFailed,
             .rootHelperRequestRefused,
             .endpointUpdatePollFailed,
             .commandObservationSocketBindFailed:
            .error
        case .daemonStarted, .enrollmentChallengePresented, .sessionEstablished,
             .policyConverged, .inventoryCollectionTriggered, .inventoryPublished,
             .operationOfferWebSocketReceived, .operationOfferLongPollReceived,
             .operationOfferLongPollFallback, .operationStarted, .operationTerminal,
             .catalogueRequestSucceeded, .selfInstallRequestSucceeded,
             .containmentStarted, .containmentTerminal, .rootHelperStarted,
             .deviceIdentityKeyRecovered,
             .endpointUpdateTrustLineage, .compiledProtocolRevision,
             .enrollmentIdentityProvider, .policyTrustRoots,
             .endpointUpdateAssessor, .endpointUpdateTarget:
            .info
        }
    }
}

package enum BrewMDMEndpointLogCause: Equatable, Sendable {
    case concurrentRun
    case unsupportedRecoveryVersion
    case bindingConflict
    case keyUnavailable
    case enrollmentFailed
    case enrollmentInvalidInput
    case enrollmentTerminal
    case enrollmentSplitOriginClaimNotFound
    case enrollmentRetryablePreapproval
    case enrollmentRetryableCompletion
    case enrollmentActiveNameConflict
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
    /// The control plane answered that no policy is assigned: not a failure.
    case noPolicyAssigned
    case stateUnavailable
    case responseRejected
    case inventoryInvalidReport
    case invalidDependencyReport
    case dependencyPackageLimitExceeded
    case dependencyCommandFailed
    case invalidDependencyOutput
    case dependencyCollectionFailed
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
    case invalidInventorySourceDiagnostic(String)
    case invalidVersionOutput
    case invalidSnapshot
    case denied
    case conflict
    case rateLimited
    case transportFailure
    case invalidResponse
    case resolveContentTypeMismatch
    case resolveContentEncodingPresent
    case resolveCacheControlMismatch
    case resolveWireContract
    case invalidRequest
    case invalidOrigin
    case requestTooLarge
    case responseTooLarge
    case custodyUnavailable
    case signingFailed
    case deviceIdentityACLRefused
    // Endpoint-update delivery. Every one of these previously produced exactly
    // the same observable behaviour as a healthy endpoint with no update
    // available: a 200 and silence. See macos-agent#39.
    case persistence
    case manifestRejected
    case manifestExpired
    case rollbackFloor
    case packageRejected
    case assessmentRejected
    case stagedPackageConflict
    case receiptConflict
    case rollbackSourceAbsent
    case invalidManifestIdentifier
    // Which admission guard refused. One `manifest-rejected` covering all of
    // these is what made macos-agent#47 undiagnosable from a log line.
    case manifestUndecodable
    case trustRootUnknown
    case signatureMismatch
    case packageIdentifierMismatch
    case developerTeamMismatch
    case agentVersionOutOfRange
    case macOSVersionOutOfRange
    case rollbackDirectiveMismatch
    // Deliberate catch-all so the mapping is total. An `unclassified` line in
    // the log is itself a finding: some error escaped the closed vocabulary.
    case unclassified
    case httpStatus(UInt16)

    package init?(httpStatusCode: Int) {
        guard (100 ... 599).contains(httpStatusCode),
              let status = UInt16(exactly: httpStatusCode)
        else {
            return nil
        }
        self = .httpStatus(status)
    }

    package var value: String {
        switch self {
        case .concurrentRun: "concurrent-run"
        case .unsupportedRecoveryVersion: "unsupported-recovery-version"
        case .bindingConflict: "binding-conflict"
        case .keyUnavailable: "key-unavailable"
        case .enrollmentFailed: "enrollment-failed"
        case .enrollmentInvalidInput: "enrollment-invalid-input"
        case .enrollmentTerminal: "enrollment-terminal"
        case .enrollmentSplitOriginClaimNotFound: "enrollment-split-origin-claim-not-found"
        case .enrollmentRetryablePreapproval: "enrollment-retryable-preapproval"
        case .enrollmentRetryableCompletion: "enrollment-retryable-completion"
        case .enrollmentActiveNameConflict: "enrollment-name-conflict-retire-existing-endpoint"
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
        case .noPolicyAssigned: "no-policy-assigned"
        case .stateUnavailable: "state-unavailable"
        case .responseRejected: "response-rejected"
        case .inventoryInvalidReport: "invalid-report"
        case .invalidDependencyReport: "invalid-dependency-report"
        case .dependencyPackageLimitExceeded: "dependency-package-limit-exceeded"
        case .dependencyCommandFailed: "dependency-command-failed"
        case .invalidDependencyOutput: "invalid-dependency-output"
        case .dependencyCollectionFailed: "dependency-collection-failed"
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
        case .invalidInventorySourceDiagnostic(let diagnostic):
            "invalid-inventory-source-\(Self.sanitizedDiagnostic(diagnostic))"
        case .invalidVersionOutput: "invalid-version-output"
        case .invalidSnapshot: "invalid-snapshot"
        case .denied: "denied"
        case .conflict: "conflict"
        case .rateLimited: "rate-limited"
        case .transportFailure: "transport-failure"
        case .invalidResponse: "invalid-response"
        case .resolveContentTypeMismatch: "resolve-content-type"
        case .resolveContentEncodingPresent: "resolve-content-encoding"
        case .resolveCacheControlMismatch: "resolve-cache-control"
        case .resolveWireContract: "resolve-wire-contract"
        case .invalidRequest: "invalid-request"
        case .invalidOrigin: "invalid-origin"
        case .requestTooLarge: "request-too-large"
        case .responseTooLarge: "response-too-large"
        case .custodyUnavailable: "custody-unavailable"
        case .signingFailed: "signing-failed"
        case .deviceIdentityACLRefused: "device-identity-acl-refused"
        case .persistence: "persistence"
        case .manifestRejected: "manifest-rejected"
        case .manifestExpired: "manifest-expired"
        case .rollbackFloor: "rollback-floor"
        case .packageRejected: "package-rejected"
        case .assessmentRejected: "assessment-rejected"
        case .stagedPackageConflict: "staged-package-conflict"
        case .receiptConflict: "receipt-conflict"
        case .rollbackSourceAbsent: "rollback-source-absent"
        case .invalidManifestIdentifier: "invalid-manifest-identifier"
        case .manifestUndecodable: "manifest-undecodable"
        case .trustRootUnknown: "trust-root-unknown"
        case .signatureMismatch: "signature-mismatch"
        case .packageIdentifierMismatch: "package-identifier-mismatch"
        case .developerTeamMismatch: "developer-team-mismatch"
        case .agentVersionOutOfRange: "agent-version-out-of-range"
        case .macOSVersionOutOfRange: "macos-version-out-of-range"
        case .rollbackDirectiveMismatch: "rollback-directive-mismatch"
        case .unclassified: "unclassified"
        case .httpStatus(let status): "http-\(status)"
        }
    }

    private static func sanitizedDiagnostic(_ diagnostic: String) -> String {
        let normalized = diagnostic.lowercased().unicodeScalars.map { scalar -> Character in
            switch scalar.value {
            case 0x61 ... 0x7a, 0x30 ... 0x39, 0x2d:
                Character(String(scalar))
            default:
                "-"
            }
        }
        let bounded = String(normalized.prefix(96))
        return bounded.isEmpty ? "unclassified" : bounded
    }
}

/// Which trust lineage a build actually verifies against.
///
/// Recorded at startup so the running process states the value its decisions
/// are made from, rather than a nearby proxy for it. On macos-agent#47 the
/// package receipt, the linked modules and `BrewMDMAgentBuild.variant` all said
/// `test` while the daemon's verifier was compiled for `production`, and every
/// signal that existed agreed with the proxy.
package enum BrewMDMEndpointLogTrustLineage: String, Equatable, Sendable {
    case testOnly = "test-only"
    case production
}

package enum BrewMDMEnrollmentLogOrigin: String, Equatable, Sendable {
    case managedConfiguration = "managed-configuration"
}
package enum BrewMDMDeviceIdentityKeyProviderLogIdentity: String, Equatable, Sendable {
    case rootHelper = "root-helper"
}
package enum BrewMDMPolicyTrustRootsLogIdentity: String, Equatable, Sendable {
    case pinnedPolicyRoot = "pinned-policy-root"
}
package enum BrewMDMEndpointUpdateGatekeeperLogIdentity: String, Equatable, Sendable {
    case darwinSecurityAssessment = "darwin-security-assessment"
}
package enum BrewMDMEndpointUpdateMetadataReaderLogIdentity: String, Equatable, Sendable {
    case xar = "xar"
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

/// Which step of a multi-step run produced the record. A cause alone says why
/// something was refused but not where, and for endpoint-update delivery the
/// same cause arises at several steps -- `persistence` from the staged read and
/// from the staged write, `rejected` from admission and from revalidation.
package enum BrewMDMEndpointLogStage: String, Equatable, Sendable {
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
    case deviceIdentity = "device-identity"
    case deviceSign = "device-sign"
    case prepareSign = "prepare-sign"
    case prepareIdentity = "prepare-identity"
    case prepareResponseTrust = "prepare-response-trust"
    case prepareBinding = "prepare-binding"
    case prepareBindingSign = "prepare-binding-sign"
    case prepareFrames = "prepare-frames"
    case prepareFrameSign = "prepare-frame-sign"
    case prepareVerify = "prepare-verify"
    case prepareRelease = "prepare-release"
}

/// The forwarded action, never the user's arguments. Only qualified terminal outcomes carry it on the wire.
package enum BrewMDMEndpointLogLocalCommand: String, Equatable, Sendable {
    case update
    case upgradeAll = "upgrade-all"
    case upgrade
    case install
    case uninstall
}

package struct BrewMDMEndpointLogRecord: Equatable, Sendable {
    package let component: BrewMDMEndpointLogComponent
    package let event: BrewMDMEndpointLogEvent
    package let stage: BrewMDMEndpointLogStage?
    package let cause: BrewMDMEndpointLogCause?
    package let errorType: BrewMDMEndpointLogErrorType?
    package let disposition: BrewMDMEndpointLogDisposition?
    package let localCommand: BrewMDMEndpointLogLocalCommand?
    /// A base64url SHA-256 digest identifying a document this record is about.
    ///
    /// The one field here that is not drawn from a closed vocabulary, and
    /// deliberately narrow: a digest of already-published material, never the
    /// material itself. It exists because a refusal that names only its guard
    /// cannot say whether the endpoint and the signer framed the same bytes,
    /// and that question cost three notarised builds to leave open.
    package let digest: String?
    package let lineage: BrewMDMEndpointLogTrustLineage?
    package let protocolRevision: String?
    package let enrollmentOrigin: BrewMDMEnrollmentLogOrigin?
    package let keyProvider: BrewMDMDeviceIdentityKeyProviderLogIdentity?
    package let policyTrustRoots: BrewMDMPolicyTrustRootsLogIdentity?
    package let gatekeeper: BrewMDMEndpointUpdateGatekeeperLogIdentity?
    package let metadataReader: BrewMDMEndpointUpdateMetadataReaderLogIdentity?
    package let packageIdentifier: String?
    package let developerTeamIdentifier: String?
    package let agentVersion: String?
    package let macOSVersion: String?

    package init(
        component: BrewMDMEndpointLogComponent,
        event: BrewMDMEndpointLogEvent,
        stage: BrewMDMEndpointLogStage? = nil,
        cause: BrewMDMEndpointLogCause? = nil,
        errorType: BrewMDMEndpointLogErrorType? = nil,
        disposition: BrewMDMEndpointLogDisposition? = nil,
        localCommand: BrewMDMEndpointLogLocalCommand? = nil,
        digest: String? = nil,
        lineage: BrewMDMEndpointLogTrustLineage? = nil,
        protocolRevision: String? = nil,
        enrollmentOrigin: BrewMDMEnrollmentLogOrigin? = nil,
        keyProvider: BrewMDMDeviceIdentityKeyProviderLogIdentity? = nil,
        policyTrustRoots: BrewMDMPolicyTrustRootsLogIdentity? = nil,
        gatekeeper: BrewMDMEndpointUpdateGatekeeperLogIdentity? = nil,
        metadataReader: BrewMDMEndpointUpdateMetadataReaderLogIdentity? = nil,
        packageIdentifier: String? = nil,
        developerTeamIdentifier: String? = nil,
        agentVersion: String? = nil,
        macOSVersion: String? = nil
    ) {
        self.component = component
        self.event = event
        self.stage = stage
        self.cause = cause
        self.errorType = errorType
        self.disposition = disposition
        self.localCommand = localCommand
        self.digest = digest
        self.lineage = lineage
        self.protocolRevision = protocolRevision
        self.enrollmentOrigin = enrollmentOrigin
        self.keyProvider = keyProvider
        self.policyTrustRoots = policyTrustRoots
        self.gatekeeper = gatekeeper
        self.metadataReader = metadataReader
        self.packageIdentifier = packageIdentifier
        self.developerTeamIdentifier = developerTeamIdentifier
        self.agentVersion = agentVersion
        self.macOSVersion = macOSVersion
    }

    package var level: BrewMDMEndpointLogLevel { event.level }

    package var message: String {
        var fields = ["event=\(event.rawValue)"]
        if let stage { fields.append("stage=\(stage.rawValue)") }
        if let cause { fields.append("cause=\(cause.value)") }
        if let errorType { fields.append("error-type=\(errorType.rawValue)") }
        if let disposition { fields.append("disposition=\(disposition.rawValue)") }
        if let localCommand { fields.append("local-command=\(localCommand.rawValue)") }
        if let digest { fields.append("digest=\(digest)") }
        if let lineage { fields.append("lineage=\(lineage.rawValue)") }
        if let protocolRevision { fields.append("protocol-revision=\(protocolRevision)") }
        if let enrollmentOrigin { fields.append("enrollment-origin=\(enrollmentOrigin.rawValue)") }
        if let keyProvider { fields.append("key-provider=\(keyProvider.rawValue)") }
        if let policyTrustRoots { fields.append("policy-trust-roots=\(policyTrustRoots.rawValue)") }
        if let gatekeeper { fields.append("gatekeeper=\(gatekeeper.rawValue)") }
        if let metadataReader { fields.append("metadata-reader=\(metadataReader.rawValue)") }
        if let packageIdentifier { fields.append("package-identifier=\(packageIdentifier)") }
        if let developerTeamIdentifier { fields.append("developer-team-identifier=\(developerTeamIdentifier)") }
        if let agentVersion { fields.append("agent-version=\(agentVersion)") }
        if let macOSVersion { fields.append("macos-version=\(macOSVersion)") }
        return fields.joined(separator: " ")
    }
}

package protocol BrewMDMEndpointLogging: Sendable {
    func record(_ record: BrewMDMEndpointLogRecord)
}

package struct BrewMDMSystemEndpointLogger: BrewMDMEndpointLogging, Sendable {
    package static let subsystem = BrewMDMAgentBuild.variant.productIdentifierPrefix

    package init() {}

    package func record(_ record: BrewMDMEndpointLogRecord) {
        let logger = Logger(
            subsystem: Self.subsystem,
            category: record.component.rawValue
        )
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
