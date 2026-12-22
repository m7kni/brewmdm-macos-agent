import BrewMDMDeviceIdentity
import BrewMDMEnrollmentTransport
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Foundation
import Synchronization

// The custodian deliberately keeps its single authority state machine in one source file.
// swiftlint:disable file_length

package protocol BrewMDMDaemonStatusUpdating: Sendable {
    func update(_ snapshot: BrewMDMDaemonStatusSnapshot)
}

package final class BrewMDMDaemonStatusStore: BrewMDMDaemonStatusUpdating,
    BrewMDMDaemonStatusProviding, @unchecked Sendable
{
    private let lock = NSLock()
    private let operationProjection: @Sendable () -> BrewMDMDaemonOperationProjection?
    private let upgradeDeferralProjection: @Sendable () -> [BrewMDMDaemonUpgradeDeferralSummary]
    private let endpointLogStatusStore: BrewMDMEndpointLogStatusStore?
    private var restartEndpointLogStatus: BrewMDMDaemonEndpointLogStreamStatus?
    private var endpointLogBootstrapResolved: Bool
    private var snapshot = BrewMDMDaemonStatusSnapshot(state: .starting)
    private var noPolicyAssigned = false

    package init(
        operationProjection: @escaping @Sendable () -> BrewMDMDaemonOperationProjection?
            = BrewMDMDaemonOperationProjection.readFromJournal,
        upgradeDeferralProjection: @escaping @Sendable () -> [BrewMDMDaemonUpgradeDeferralSummary]
            = BrewMDMDaemonUpgradeDeferralProjection.readFromStore,
        endpointLogStatusStore: BrewMDMEndpointLogStatusStore? = nil
    ) {
        self.operationProjection = operationProjection
        self.upgradeDeferralProjection = upgradeDeferralProjection
        self.endpointLogStatusStore = endpointLogStatusStore
        restartEndpointLogStatus = endpointLogStatusStore.flatMap { try? $0.read() }
        endpointLogBootstrapResolved = endpointLogStatusStore == nil
    }

    package func update(_ snapshot: BrewMDMDaemonStatusSnapshot) {
        lock.withLock {
            if snapshot.state == .awaitingApproval,
               let verificationURI = snapshot.verificationURI,
               let locatorCode = snapshot.locatorCode,
               let expiresAt = snapshot.expiresAt,
               let merged = try? BrewMDMDaemonStatusSnapshot.awaitingApproval(
                verificationURI: verificationURI,
                locatorCode: locatorCode,
                expiresAt: expiresAt,
                locatorRotated: snapshot.locatorRotated,
                endpointLogStream: self.snapshot.endpointLogStream
               )
            {
                self.snapshot = merged
                return
            }
            guard snapshot.state != .awaitingApproval,
                  snapshot.lastCheckInAt == nil,
                  snapshot.compliance == .notEvaluated,
                  snapshot.activeOperation == nil,
                  snapshot.recentOperation == nil,
                  let merged = try? BrewMDMDaemonStatusSnapshot.status(
                    state: snapshot.state,
                    blockingReason: snapshot.blockingReason,
                    lastCheckInAt: self.snapshot.lastCheckInAt,
                    compliance: self.snapshot.compliance,
                    complianceOutcome: self.snapshot.complianceOutcome,
                    activeOperation: self.snapshot.activeOperation,
                    recentOperation: self.snapshot.recentOperation,
                    operationHistory: self.snapshot.operationHistory,
                    installedVersions: self.snapshot.installedVersions,
                    administratorContact: self.snapshot.administratorContact,
                    endpointLogStream: self.snapshot.endpointLogStream,
                    enrollmentApprovalSource: snapshot.enrollmentApprovalSource
                        ?? self.snapshot.enrollmentApprovalSource,
                    upgradeDeferrals: snapshot.upgradeDeferrals.isEmpty
                        ? self.snapshot.upgradeDeferrals
                        : snapshot.upgradeDeferrals
                  )
            else {
                self.snapshot = snapshot
                return
            }
            self.snapshot = merged
        }
    }

    /// Notes how the latest policy refresh ended. A refresh that got no answer
    /// says nothing about assignment, so it keeps the previous one.
    package func recordPolicyRefresh(failure: PolicyRefreshError?) {
        lock.withLock {
            switch failure {
            case .noPolicyAssigned:
                noPolicyAssigned = true
            case .unavailable, .cancelled:
                break
            case nil, .authorityChanged, .stateUnavailable, .responseRejected:
                noPolicyAssigned = false
            }
        }
    }

    /// Display only. Stored trust without a policy means "none assigned" only
    /// while that is the control plane's latest answer; after a policy that
    /// failed verification it means the policy could not be verified.
    package func policyState(stored record: PolicyTrustStoreRecord?) -> BrewMDMDaemonPolicyState {
        guard case .valid(let state)? = record else { return .unverified }
        if state.lastKnownGood != nil { return .active }
        return lock.withLock { noPolicyAssigned } ? .notAssigned : .unverified
    }

    package func recordCheckIn(at timestamp: UInt64) throws {
        try replace { snapshot in
            try BrewMDMDaemonStatusSnapshot.status(
                state: snapshot.state,
                blockingReason: snapshot.blockingReason,
                lastCheckInAt: timestamp,
                compliance: snapshot.compliance,
                complianceOutcome: snapshot.complianceOutcome,
                activeOperation: snapshot.activeOperation,
                recentOperation: snapshot.recentOperation,
                operationHistory: snapshot.operationHistory,
                installedVersions: snapshot.installedVersions,
                administratorContact: snapshot.administratorContact,
                endpointLogStream: snapshot.endpointLogStream,
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource,
                upgradeDeferrals: snapshot.upgradeDeferrals
            )
        }
    }

    package func recordCompliance(
        _ compliance: BrewMDMDaemonComplianceState,
        outcome: HomebrewContainmentOutcomeV1? = nil
    ) throws {
        try replace { snapshot in
            try BrewMDMDaemonStatusSnapshot.status(
                state: snapshot.state,
                blockingReason: snapshot.blockingReason,
                lastCheckInAt: snapshot.lastCheckInAt,
                compliance: compliance,
                complianceOutcome: outcome,
                activeOperation: snapshot.activeOperation,
                recentOperation: snapshot.recentOperation,
                operationHistory: snapshot.operationHistory,
                installedVersions: snapshot.installedVersions,
                administratorContact: snapshot.administratorContact,
                endpointLogStream: snapshot.endpointLogStream,
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource,
                upgradeDeferrals: snapshot.upgradeDeferrals
            )
        }
    }

    package func recordOperations(
        active: BrewMDMDaemonOperationSummary?,
        recent: BrewMDMDaemonOperationSummary?
    ) throws {
        try replace { snapshot in
            try BrewMDMDaemonStatusSnapshot.status(
                state: snapshot.state,
                blockingReason: snapshot.blockingReason,
                lastCheckInAt: snapshot.lastCheckInAt,
                compliance: snapshot.compliance,
                complianceOutcome: snapshot.complianceOutcome,
                activeOperation: active,
                recentOperation: recent,
                operationHistory: snapshot.operationHistory,
                installedVersions: snapshot.installedVersions,
                administratorContact: snapshot.administratorContact,
                endpointLogStream: snapshot.endpointLogStream,
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource,
                upgradeDeferrals: snapshot.upgradeDeferrals
            )
        }
    }

    package func recordInstalledVersions(_ versions: [BrewMDMDaemonInstalledVersion]) throws {
        try replace { snapshot in
            try BrewMDMDaemonStatusSnapshot.status(
                state: snapshot.state,
                blockingReason: snapshot.blockingReason,
                lastCheckInAt: snapshot.lastCheckInAt,
                compliance: snapshot.compliance,
                complianceOutcome: snapshot.complianceOutcome,
                activeOperation: snapshot.activeOperation,
                recentOperation: snapshot.recentOperation,
                operationHistory: snapshot.operationHistory,
                installedVersions: versions,
                administratorContact: snapshot.administratorContact,
                endpointLogStream: snapshot.endpointLogStream,
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource,
                upgradeDeferrals: snapshot.upgradeDeferrals
            )
        }
    }

    package func recordAdministratorContact(
        _ contact: VerifiedPolicyAdministratorContactPresentation?
    ) throws {
        try replace { snapshot in
            try BrewMDMDaemonStatusSnapshot.status(
                state: snapshot.state,
                blockingReason: snapshot.blockingReason,
                lastCheckInAt: snapshot.lastCheckInAt,
                compliance: snapshot.compliance,
                complianceOutcome: snapshot.complianceOutcome,
                activeOperation: snapshot.activeOperation,
                recentOperation: snapshot.recentOperation,
                operationHistory: snapshot.operationHistory,
                installedVersions: snapshot.installedVersions,
                administratorContact: contact.map {
                    BrewMDMDaemonAdministratorContact(email: $0.email)
                },
                endpointLogStream: snapshot.endpointLogStream,
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource,
                upgradeDeferrals: snapshot.upgradeDeferrals
            )
        }
    }

    package func recordUpgradeDeferrals(
        _ deferrals: [BrewMDMDaemonUpgradeDeferralSummary]
    ) throws {
        try replace { snapshot in
            try BrewMDMDaemonStatusSnapshot.status(
                state: snapshot.state,
                blockingReason: snapshot.blockingReason,
                lastCheckInAt: snapshot.lastCheckInAt,
                compliance: snapshot.compliance,
                complianceOutcome: snapshot.complianceOutcome,
                activeOperation: snapshot.activeOperation,
                recentOperation: snapshot.recentOperation,
                operationHistory: snapshot.operationHistory,
                installedVersions: snapshot.installedVersions,
                administratorContact: snapshot.administratorContact,
                endpointLogStream: snapshot.endpointLogStream,
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource,
                upgradeDeferrals: deferrals
            )
        }
    }

    package func recordEndpointLogStream(
        _ endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus
    ) throws {
        do {
            if endpointLogStream.state != .statusUnavailable {
                try endpointLogStatusStore?.persist(endpointLogStream)
            }
            try replaceEndpointLogStreamInMemory(endpointLogStream, resolvingBootstrap: true)
        } catch {
            try replaceEndpointLogStreamInMemory(.statusUnavailable, resolvingBootstrap: true)
        }
    }

    /// Resolves the one launch-time fallback only when the first durable
    /// outbox status read fails. Configured enabled/expired evidence may be
    /// presented; every other persisted or absent state remains unavailable.
    package func recordEndpointLogStreamReadFailure(now: UInt64) {
        try? lock.withLock {
            guard !endpointLogBootstrapResolved else { return }
            endpointLogBootstrapResolved = true
            defer { restartEndpointLogStatus = nil }
            let fallback: BrewMDMDaemonEndpointLogStreamStatus
            switch restartEndpointLogStatus?.state {
            case .enabled:
                guard let stored = restartEndpointLogStatus,
                      let expiry = stored.expiresAt
                else {
                    return try replaceEndpointLogStreamLocked(.statusUnavailable)
                }
                fallback = try BrewMDMDaemonEndpointLogStreamStatus(
                    state: expiry <= now ? .expired : .enabled,
                    expiresAt: expiry,
                    deliveryHealth: stored.deliveryHealth,
                    lastAcknowledgedSequence: stored.lastAcknowledgedSequence
                )
            case .expired:
                guard let stored = restartEndpointLogStatus,
                      let expiry = stored.expiresAt,
                      expiry <= now
                else {
                    return try replaceEndpointLogStreamLocked(.statusUnavailable)
                }
                fallback = stored
            case .disabled, .neverConfigured, .constructionFailed,
                 .statusUnavailable, .none:
                fallback = .statusUnavailable
            }
            try replaceEndpointLogStreamLocked(fallback)
        }
    }

    private func replaceEndpointLogStreamInMemory(
        _ endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus,
        resolvingBootstrap: Bool
    ) throws {
        try lock.withLock {
            if resolvingBootstrap {
                endpointLogBootstrapResolved = true
                restartEndpointLogStatus = nil
            }
            try replaceEndpointLogStreamLocked(endpointLogStream)
        }
    }

    private func replaceEndpointLogStreamLocked(
        _ endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus
    ) throws {
        if snapshot.state == .awaitingApproval,
           let verificationURI = snapshot.verificationURI,
           let locatorCode = snapshot.locatorCode,
           let expiresAt = snapshot.expiresAt
        {
            snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
                verificationURI: verificationURI,
                locatorCode: locatorCode,
                expiresAt: expiresAt,
                locatorRotated: snapshot.locatorRotated,
                endpointLogStream: endpointLogStream
            )
            return
        }
        snapshot = try BrewMDMDaemonStatusSnapshot.status(
            state: snapshot.state,
            blockingReason: snapshot.blockingReason,
            lastCheckInAt: snapshot.lastCheckInAt,
            compliance: snapshot.compliance,
            complianceOutcome: snapshot.complianceOutcome,
            activeOperation: snapshot.activeOperation,
            recentOperation: snapshot.recentOperation,
            operationHistory: snapshot.operationHistory,
            installedVersions: snapshot.installedVersions,
            administratorContact: snapshot.administratorContact,
            endpointLogStream: endpointLogStream,
            enrollmentApprovalSource: snapshot.enrollmentApprovalSource,
            upgradeDeferrals: snapshot.upgradeDeferrals
        )
    }

    package func daemonStatus() -> BrewMDMDaemonStatusSnapshot {
        let stored = lock.withLock { snapshot }
        guard stored.state != .awaitingApproval else { return stored }
        let operations = operationProjection()
        let deferrals = upgradeDeferralProjection()
        guard operations != nil || !deferrals.isEmpty,
              let projected = try? BrewMDMDaemonStatusSnapshot.status(
                state: stored.state,
                blockingReason: stored.blockingReason,
                lastCheckInAt: [stored.lastCheckInAt, operations?.lastCheckInAt]
                    .compactMap { $0 }
                    .max(),
                compliance: stored.compliance,
                complianceOutcome: stored.complianceOutcome,
                activeOperation: operations != nil ? operations?.active : stored.activeOperation,
                recentOperation: operations != nil ? operations?.recent : stored.recentOperation,
                operationHistory: operations.map { $0.history.filter(\.state.isTerminal) }
                    ?? stored.operationHistory,
                installedVersions: stored.installedVersions,
                administratorContact: stored.administratorContact,
                endpointLogStream: stored.endpointLogStream,
                enrollmentApprovalSource: stored.enrollmentApprovalSource,
                upgradeDeferrals: deferrals.isEmpty ? stored.upgradeDeferrals : deferrals
              )
        else {
            return stored
        }
        return projected
    }

    private func replace(
        _ replacement: (BrewMDMDaemonStatusSnapshot) throws
            -> BrewMDMDaemonStatusSnapshot
    ) throws {
        try lock.withLock {
            guard snapshot.state != .awaitingApproval else {
                throw BrewMDMDaemonStatusError.invalidSnapshot
            }
            snapshot = try replacement(snapshot)
        }
    }
}

package struct BrewMDMDaemonOperationProjection: Sendable {
    package let active: BrewMDMDaemonOperationSummary?
    package let recent: BrewMDMDaemonOperationSummary?
    package let history: [BrewMDMDaemonOperationSummary]
    package let lastCheckInAt: UInt64?

    package init(
        active: BrewMDMDaemonOperationSummary?,
        recent: BrewMDMDaemonOperationSummary?,
        history: [BrewMDMDaemonOperationSummary] = [],
        lastCheckInAt: UInt64? = nil
    ) {
        self.active = active
        self.recent = recent
        self.history = history
        self.lastCheckInAt = lastCheckInAt
    }

    package static func readFromJournal() -> Self? {
        let journal = DarwinHomebrewRemoteOperationJournal()
        guard let envelope = try? journal.read(),
              let record = try? decodeOperationJournalRecordV1(envelope.record),
              let offer = try? decodeOperationOfferV1(envelope.offer),
              let entries = try? journal.presentationHistory()
        else {
            return nil
        }
        let history = entries.reversed()
            .filter { $0.finishedAt != nil }
            .compactMap(summary)
            .prefix(Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount))
        let current = entries.last { $0.finishedAt == nil }
        let terminalEntry = entries.last {
            $0.finishedAt != nil
                && $0.operation == offer.operation.rawValue
                && $0.targetKind == offer.target.kind.rawValue
                && $0.targetIdentity == offer.target.identity
        }
        if let terminal = try? terminalSummary(
            presentationID: terminalEntry?.presentationID,
            record: record,
            offer: offer,
            envelope: envelope
        ) {
            return Self(
                active: nil,
                recent: terminal,
                history: Array(history),
                lastCheckInAt: record.updatedAt
            )
        }
        let state: BrewMDMDaemonOperationState
        switch record.phase {
        case "received", "preflight-accepted":
            state = .offered
        case "start-accepted", "terminal":
            state = .running
        default:
            return nil
        }
        guard let active = try? BrewMDMDaemonOperationSummary(
            presentationID: current?.presentationID ?? UUID(),
            operation: offer.operation,
            targetKind: offer.target.kind,
            targetIdentity: offer.target.identity,
            state: state,
            finishedAt: nil
        ) else {
            return nil
        }
        return Self(active: active, recent: nil, history: Array(history), lastCheckInAt: record.updatedAt)
    }

    private static func terminalSummary(
        presentationID: UUID?,
        record: OperationJournalRecordV1,
        offer: OperationOfferV1,
        envelope: JournalEnvelopeV1
    ) throws -> BrewMDMDaemonOperationSummary? {
        let state: BrewMDMDaemonOperationState
        let finishedAt: UInt64
        switch record.terminalDisposition {
        case "completed":
            let report = try envelope.report.map(decodeHomebrewContainmentReportV1)
            let resultReceipt = try envelope.resultReceipt.map(
                decodeOperationResultReceiptV1
            )
            if let report {
                state = operationState(for: report)
            } else if let resultReceipt {
                state = resultReceipt.targetState == "succeeded" ? .succeeded : .failed
            } else {
                state = .failed
            }
            finishedAt = try envelope.result.map(decodeOperationResultV1)?.completedAt
                ?? envelope.resultReceipt.map(decodeOperationResultReceiptV1)?.acceptedAt
                ?? record.updatedAt
        case "prelaunch-failed", "post-start-failed":
            guard let receipt = try envelope.failureReceipt.map(decodeOperationFailureReceiptV1)
            else {
                return nil
            }
            state = .failed
            finishedAt = receipt.acceptedAt
        default:
            return nil
        }
        return try BrewMDMDaemonOperationSummary(
            presentationID: presentationID ?? UUID(),
            operation: offer.operation,
            targetKind: offer.target.kind,
            targetIdentity: offer.target.identity,
            state: state,
            finishedAt: finishedAt
        )
    }

    private static func summary(_ entry: OperationPresentationEntry) -> BrewMDMDaemonOperationSummary? {
        guard let operation = HomebrewPolicyOperationV1(rawValue: entry.operation),
              let targetKind = HomebrewPackageKindV1(rawValue: entry.targetKind),
              let state = BrewMDMDaemonOperationState(rawValue: entry.state)
        else { return nil }
        return try? BrewMDMDaemonOperationSummary(
            presentationID: entry.presentationID,
            operation: operation,
            targetKind: targetKind,
            targetIdentity: entry.targetIdentity,
            state: state,
            finishedAt: entry.finishedAt
        )
    }

    private static func operationState(
        for report: HomebrewContainmentReportV1
    ) -> BrewMDMDaemonOperationState {
        switch report.outcome {
        case .targetDenied, .predictedMemberDenied:
            .denied
        case .executedContained, .executedWithAdmittedDivergence:
            .succeeded
        case .policyUnavailableOrCorrupt, .predictionUnavailableOrAmbiguous,
             .preStateChanged, .executionFailedContained, .containmentBreach,
             .containmentUnknown:
            .failed
        }
    }
}

package enum BrewMDMDaemonUpgradeDeferralProjection {
    package static func readFromStore() -> [BrewMDMDaemonUpgradeDeferralSummary] {
        read(from: DarwinUpgradeSafetyDeferralStore(), now: currentUnixSeconds())
    }

    package static func read(
        from store: DarwinUpgradeSafetyDeferralStore,
        now: UInt64
    ) -> [BrewMDMDaemonUpgradeDeferralSummary] {
        summaries(from: store.companionProjections(now: now))
    }

    package static func summaries(
        from projections: [UpgradeSafetyCompanionProjection]
    ) -> [BrewMDMDaemonUpgradeDeferralSummary] {
        projections.compactMap { item in
            let state: BrewMDMDaemonUpgradeDeferralState
            switch item.state {
            case .deferredBlockingProcess: state = .deferredBlockingProcess
            case .deferredQuietHours: state = .deferredQuietHours
            case .notificationGrace: state = .notificationGrace
            case .detectionUnavailable: state = .detectionUnavailable
            case .deadlineBlockedDetectionUnavailable: state = .deadlineBlockedDetectionUnavailable
            case .deadlineForced: state = .deadlineForced
            case .deadlineStarted: state = .deadlineStarted
            }
            let disposition: BrewMDMDaemonUpgradeDeadlineDisposition
            switch item.deadlineDisposition {
            case .notReached: disposition = .notReached
            case .blockedDetectionUnavailable: disposition = .blockedDetectionUnavailable
            case .forced: disposition = .forced
            }
            return try? BrewMDMDaemonUpgradeDeferralSummary(
                presentationID: item.presentationID,
                targetKind: item.targetKind,
                targetIdentity: item.targetIdentity,
                targetVersion: item.targetVersion,
                state: state,
                deadlineDisposition: disposition,
                deadlineAt: item.deadlineAt,
                deferralCount: item.deferralCount,
                observedBlockingProcessCount: item.observedBlockingProcessCount,
                nextEvaluationAt: item.nextEvaluationAt,
                notificationGraceEndsAt: item.notificationGraceEndsAt,
                observedAt: item.observedAt
            )
        }
    }

    private static func currentUnixSeconds() -> UInt64 {
        let seconds = Date().timeIntervalSince1970
        return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
    }
}

package actor BrewMDMEnrollmentCustodian: DeviceSessionAcquiring {
    private enum RunState {
        case idle
        case running
        case established
    }

    private let configurationReader: any BrewMDMEnrollmentConfigurationReading
    private let keyProvider: any DeviceIdentityKeyProvider
    private let enrollmentStarter: any BrewMDMEnrollmentStarting
    private let preauthorisationConsumer: any BrewMDMPreauthorisationConsuming
    private let transitionJournal: DarwinBrewMDMPreauthorisedTransitionJournal?
    private let bindingStore: any BrewMDMEnrollmentBindingStoring
    private let sessionMinter: any BrewMDMDeviceSessionMinting
    private let statusUpdater: any BrewMDMDaemonStatusUpdating
    private let logger: any BrewMDMEndpointLogging
    private let sleep: @Sendable (UInt64) async throws -> Void
    private let now: @Sendable () -> UInt64
    /// Draws the jittered wait for an error backoff, given its ceiling in seconds.
    private let jitter: @Sendable (UInt64) -> UInt64
    private var runState = RunState.idle
    private var attemptedManagedEnrollment = false
    private var scriptBootstrapInProgress = false
    private var scriptBootstrapGeneration: UUID?
    // The synchronous policy transaction cannot await this actor. Revoke its
    // observation before changing a session, including on release or remint.
    private nonisolated let scriptSession = Mutex<(identity: ObjectIdentifier, generation: UUID)?>(nil)

    nonisolated func scriptSessionCheck(for credential: DeviceSessionCredential) -> @Sendable () throws -> Void {
        let generation = scriptSession.withLock { active in
            active?.identity == ObjectIdentifier(credential) ? active?.generation : nil
        }
        return { [self] in
            try scriptSession.withLock { active in
                guard let generation, active?.generation == generation else {
                    throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
                }
            }
        }
    }

    /// Cached across every consumer. `didSet` keeps the freshness stamp attached
    /// to the credential rather than to the several places that assign it, so a
    /// new assignment site cannot forget to stamp one and silently reintroduce
    /// an ageless cache.
    private var activeSession: DeviceSessionCredential? {
        willSet { scriptSession.withLock { $0 = nil } }
        didSet {
            activeSessionLastHandedOutAt = activeSession == nil ? nil : now()
            scriptBootstrapGeneration = nil
            if activeSession == nil { activeSessionBinding = nil }
        }
    }
    private var activeSessionBinding: BrewMDMEnrollmentBinding?

    private func rememberSession(
        _ credential: DeviceSessionCredential, binding: BrewMDMEnrollmentBinding
    ) {
        activeSession = credential
        activeSessionBinding = binding
        scriptSession.withLock { $0 = (ObjectIdentifier(credential), UUID()) }
    }

    /// Refuse a read if the bound origin, enrolment or exact bearer has changed.
    package func requireCurrentReportingSession(
        _ credential: DeviceSessionCredential, binding: BrewMDMEnrollmentBinding
    ) async throws {
        let context = try await verifiedReportingContext()
        guard runState == .established, context.binding == binding,
              activeSessionBinding == binding, activeSession === credential
        else { throw DeviceSessionAcquisitionError.retryable(retryAfter: nil) }
    }

    private let lifecycleBoundary: @Sendable (String) throws -> Void
    /// The forced managed-preference token for an API origin, read when a claim starts.
    private let managedEnrollmentToken: @Sendable (String) -> Data?
    /// Set while an unenrolled Mac waits for its configuration, so the wait is logged once.
    private var awaitingConfiguration = false

    /// When the cached session was last handed to a consumer, which is also the
    /// last time the server's idle timer for it was touched -- a consumer that
    /// takes the credential is about to make a request with it.
    private var activeSessionLastHandedOutAt: UInt64?
    private var sessionMintLeader: UUID?
    private var sessionMintWaiters: [
        UUID: CheckedContinuation<DeviceSessionCredential, Error>
    ] = [:]

    package init(
        configurationReader: any BrewMDMEnrollmentConfigurationReading,
        keyProvider: any DeviceIdentityKeyProvider,
        enrollmentStarter: any BrewMDMEnrollmentStarting,
        preauthorisationConsumer: any BrewMDMPreauthorisationConsuming =
            BrewMDMAbsentPreauthorisationConsumer(),
        transitionJournal: DarwinBrewMDMPreauthorisedTransitionJournal? = nil,
        bindingStore: any BrewMDMEnrollmentBindingStoring,
        sessionMinter: any BrewMDMDeviceSessionMinting,
        statusUpdater: any BrewMDMDaemonStatusUpdating,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger(),
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        lifecycleBoundary: @escaping @Sendable (String) throws -> Void = { _ in },
        managedEnrollmentToken: (@Sendable (String) -> Data?)? = nil,
        now: @escaping @Sendable () -> UInt64 = {
            UInt64(Date().timeIntervalSince1970.rounded(.down))
        },
        jitter: @escaping @Sendable (UInt64) -> UInt64 = { ceiling in
            UInt64.random(in: 0 ... ceiling)
        }
    ) {
        self.configurationReader = configurationReader
        self.keyProvider = keyProvider
        self.enrollmentStarter = enrollmentStarter
        self.preauthorisationConsumer = preauthorisationConsumer
        self.transitionJournal = transitionJournal
        self.bindingStore = bindingStore
        self.sessionMinter = sessionMinter
        self.statusUpdater = statusUpdater
        self.logger = logger
        self.sleep = sleep
        self.now = now
        self.jitter = jitter
        self.lifecycleBoundary = lifecycleBoundary
        self.managedEnrollmentToken = managedEnrollmentToken ?? { origin in
            ManagedEnrollmentPreference.read(origin: origin)
        }
    }

    package func establishSession() async throws {
        // Only a run in progress is refused. A retry after the startup released the
        // established session (a later startup step failed) must remint.
        guard runState != .running else {
            logger.record(.init(
                component: .daemon,
                event: .enrollmentRefused,
                cause: .concurrentRun
            ))
            throw BrewMDMEnrollmentCustodyError.concurrentRun
        }
        if !awaitingConfiguration {
            logger.record(.init(component: .daemon, event: .enrollmentAttempt))
        }
        runState = .running
        do {
            let configured = try readConfiguration()
            let signingKey: any DeviceIdentitySigningKey
            do {
                signingKey = try await keyProvider.loadOrCreateSigningKey()
            } catch {
                throw BrewMDMEnrollmentCustodyError.keyUnavailable
            }
            let fingerprint = try await Self.fingerprint(signingKey)
            guard let configuration = configured else {
                try await resumeWithoutConfiguration(signingKey: signingKey, fingerprint: fingerprint)
                return
            }
            if awaitingConfiguration {
                // The wait is over, so this attempt has something to try.
                awaitingConfiguration = false
                logger.record(.init(component: .daemon, event: .enrollmentAttempt))
            }
            let preAuthorization = configuration.enrollmentTokenSource == nil
                ? try preauthorisationConsumer.consume() : nil
            let durableTransition = try transitionJournal?.read()
            var resumeWithInteractiveFallback = false
            do {
                let binding = try bindingStore.read(
                    verifyingWith: try await signingKey.publicKeyX963()
                )
                try Self.requireCurrentPlatformPrefix(binding)
                guard binding.origin == configuration.origin.url.absoluteString,
                      binding.keyFingerprint == fingerprint
                else {
                    throw BrewMDMEnrollmentCustodyError.bindingConflict
                }
                // A verified binding takes precedence over newly staged material.
                // Do not retain a capability on an already enrolled Mac.
                if let preAuthorization {
                    try preauthorisationConsumer.remove(preAuthorization)
                }
                if configuration.enrollmentTokenSource == .file,
                   let staged = try preauthorisationConsumer.consume() {
                    try preauthorisationConsumer.remove(staged)
                }
                if durableTransition?.phase == .enrolled {
                    try transitionJournal?.removeAfterTerminal()
                }
                try await resumeSession(binding: binding, signingKey: signingKey)
                return
            } catch BrewMDMEnrollmentBindingError.absent {
                // The daemon owns a new memory-only interactive claim below.
                if durableTransition == nil,
                   preAuthorization == nil,
                   configuration.instanceId != nil,
                   configuration.authorizationId != nil
                {
                    do {
                        try await enrollmentStarter.releasePreauthorisedBindingAfterTerminal()
                        resumeWithInteractiveFallback = true
                    } catch BrewMDMRootHelperDeviceIdentityClientError.custodyUnavailable {
                        // No authenticated zero-use cleanup acknowledgement exists.
                        // Recovery below must keep the helper coordinate blocking.
                    }
                }
            }

            let result = try await enroll(
                configuration: configuration,
                signingKey: signingKey,
                preAuthorization: durableTransition == nil
                    || durableTransition?.phase == .bindingMayHaveDispatched
                    ? preAuthorization
                    : nil,
                retainedPreAuthorization: preAuthorization,
                startInteractive: resumeWithInteractiveFallback
            )
            try await finishEnrollment(result, configuration: configuration, signingKey: signingKey, fingerprint: fingerprint)
            runState = .established
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(
                state: .enrolled,
                enrollmentApprovalSource: Self.statusApprovalSource(result.approvalProvenance)
            ))
            logger.record(.init(component: .daemon, event: .sessionEstablished))
        } catch is CancellationError {
            runState = .idle
            throw CancellationError()
        } catch is BrewMDMEnrollmentNotConfigured {
            // Waiting is not a refusal: report it and let the next attempt read again.
            runState = .idle
            activeSession = nil
            awaitingConfiguration = true
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .notConfigured))
            throw BrewMDMEnrollmentNotConfigured()
        } catch {
            runState = .idle
            activeSession = nil
            awaitingConfiguration = false
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .failedClosed))
            logger.record(.init(
                component: .daemon,
                event: .enrollmentRefused,
                cause: Self.logCause(error)
            ))
            throw error
        }
    }

    /// The configuration, or nil when neither a file nor a forced preference supplies one.
    private nonisolated func readConfiguration() throws -> BrewMDMEnrollmentConfiguration? {
        do {
            return try configurationReader.read()
        } catch is BrewMDMEnrollmentNotConfigured {
            return nil
        }
    }

    /// The origin an enrolled Mac talks to. A configured origin must equal the bound one.
    /// With no configuration left, the verified binding's own origin stands.
    private static func boundOrigin(
        of binding: BrewMDMEnrollmentBinding,
        configured: BrewMDMEnrollmentConfiguration?
    ) throws -> URL {
        if let configured {
            guard binding.origin == configured.origin.url.absoluteString else {
                throw BrewMDMEnrollmentCustodyError.bindingConflict
            }
            return configured.origin.url
        }
        guard let url = URL(string: binding.origin), url.absoluteString == binding.origin,
              (try? EnrollmentOrigin(url)) != nil
        else {
            throw BrewMDMEnrollmentCustodyError.bindingConflict
        }
        return url
    }

    /// An enrolled Mac keeps working from its verified binding when the file and the
    /// profile are both gone. An unenrolled one waits for either.
    private func resumeWithoutConfiguration(
        signingKey: any DeviceIdentitySigningKey,
        fingerprint: Data
    ) async throws {
        let binding: BrewMDMEnrollmentBinding
        do {
            binding = try bindingStore.read(verifyingWith: try await signingKey.publicKeyX963())
        } catch BrewMDMEnrollmentBindingError.absent {
            throw BrewMDMEnrollmentNotConfigured()
        }
        try Self.requireCurrentPlatformPrefix(binding)
        guard binding.keyFingerprint == fingerprint else {
            throw BrewMDMEnrollmentCustodyError.bindingConflict
        }
        _ = try Self.boundOrigin(of: binding, configured: nil)
        try await resumeSession(binding: binding, signingKey: signingKey)
    }

    private func resumeSession(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws {
        let credential = try await mintSession(binding: binding, signingKey: signingKey)
        rememberSession(credential, binding: binding)
        awaitingConfiguration = false
        runState = .established
        statusUpdater.update(BrewMDMDaemonStatusSnapshot(
            state: .enrolled,
            enrollmentApprovalSource: Self.statusApprovalSource(binding.approvalProvenance)
        ))
        logger.record(.init(component: .daemon, event: .sessionEstablished))
    }

    package func hasActiveSession() -> Bool {
        activeSession != nil
    }

    package func releaseEstablishedSession() {
        activeSession = nil
    }

    package func invalidateSession(rejectedCredential: DeviceSessionCredential) async {
        guard activeSession === rejectedCredential else { return }
        activeSession = nil
    }

    /// A cached session may be reused only while the server's idle timer for it
    /// cannot have run out.
    ///
    /// The device session idle lifetime and the endpoint-update poll interval are
    /// both 300 seconds, so a poller that sleeps one interval and then reuses a
    /// cached credential is racing that credential's expiry every single time
    /// (macos-agent#46). Frequent consumers -- policy convergence, the operations
    /// stream -- kept the cache warm and never noticed; the slowest consumer paid
    /// for it, and the 401-then-retry that usually rescued it read as routine
    /// token refresh in the server log.
    ///
    /// The margin is the touch interval, not a number invented here: a consumer
    /// that has not touched a session within that interval cannot assume it is
    /// still alive.
    private static let sessionReuseWindowSeconds: UInt64 = {
        let lifetime = DeviceAuthenticationV2Limits.deviceSessionIdleLifetimeSeconds
        let touch = DeviceAuthenticationV2Limits.deviceSessionIdleTouchIntervalSeconds
        precondition(lifetime > touch, "idle lifetime must exceed the touch interval")
        return UInt64(lifetime - touch)
    }()

    private func reusableSession() -> DeviceSessionCredential? {
        guard let session = activeSession, let handedOut = activeSessionLastHandedOutAt else {
            return nil
        }
        let elapsed = now().subtractingReportingOverflow(handedOut)
        guard !elapsed.overflow, elapsed.partialValue < Self.sessionReuseWindowSeconds else {
            // Treat an aged-out cache as absent rather than handing out a
            // credential the server has probably already dropped.
            activeSession = nil
            activeSessionLastHandedOutAt = nil
            return nil
        }
        activeSessionLastHandedOutAt = now()
        return session
    }

    package func reportingOrigin() async throws -> URL {
        try await verifiedReportingContext().origin
    }

    package func verifiedReportingContext() async throws -> (origin: URL, binding: BrewMDMEnrollmentBinding) {
        guard runState == .established else {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
        do {
            let configured = try readConfiguration()
            let signingKey = try await keyProvider.loadOrCreateSigningKey()
            let binding = try bindingStore.read(
                verifyingWith: try await signingKey.publicKeyX963()
            )
            try Self.requireCurrentPlatformPrefix(binding)
            let origin = try Self.boundOrigin(of: binding, configured: configured)
            guard binding.keyFingerprint == (try await Self.fingerprint(signingKey)) else {
                throw BrewMDMEnrollmentCustodyError.bindingConflict
            }
            return (origin, binding)
        } catch BrewMDMEnrollmentCustodyError.bindingConflict {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.absent {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.corrupt {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.unsafeRecord {
            throw DeviceSessionAcquisitionError.terminal
        } catch {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
    }

    package func acquireSession() async throws -> DeviceSessionCredential {
        guard runState == .established else {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
        do {
            let configured = try readConfiguration()
            let signingKey = try await keyProvider.loadOrCreateSigningKey()
            let binding = try bindingStore.read(
                verifyingWith: try await signingKey.publicKeyX963()
            )
            try Self.requireCurrentPlatformPrefix(binding)
            _ = try Self.boundOrigin(of: binding, configured: configured)
            guard binding.keyFingerprint == (try await Self.fingerprint(signingKey)) else {
                throw BrewMDMEnrollmentCustodyError.bindingConflict
            }
            if let session = reusableSession() {
                return session
            }
            let session = try await sharedSessionMint(
                binding: binding,
                signingKey: signingKey
            )
            try Task.checkCancellation()
            return session
        } catch is CancellationError {
            throw DeviceSessionAcquisitionError.cancelled
        } catch let error as DeviceSessionAcquisitionError {
            throw error
        } catch BrewMDMEnrollmentCustodyError.bindingConflict {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.absent {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.corrupt {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.unsafeRecord {
            throw DeviceSessionAcquisitionError.terminal
        } catch {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
    }

    private func sharedSessionMint(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        guard sessionMintLeader == nil else {
            return try await waitForSharedSessionMint()
        }
        let leader = UUID()
        sessionMintLeader = leader
        do {
            let session = try await sessionMinter.mint(
                binding: binding,
                signingKey: signingKey
            )
            rememberSession(session, binding: binding)
            finishSharedSessionMint(.success(session), ledBy: leader)
            return session
        } catch {
            let followerError: any Error = switch error as? DeviceSessionAcquisitionError {
            case .cancelled: DeviceSessionAcquisitionError.retryable(retryAfter: nil)
            case .retryable, .terminal, nil:
                error is CancellationError
                    ? DeviceSessionAcquisitionError.retryable(retryAfter: nil)
                    : error
            }
            finishSharedSessionMint(.failure(followerError), ledBy: leader)
            throw error
        }
    }

    private func waitForSharedSessionMint() async throws -> DeviceSessionCredential {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                sessionMintWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelSharedSessionMintWaiter(waiterID) }
        }
    }

    private func cancelSharedSessionMintWaiter(_ waiterID: UUID) {
        sessionMintWaiters.removeValue(forKey: waiterID)?.resume(
            throwing: CancellationError()
        )
    }

    private func finishSharedSessionMint(
        _ result: Result<DeviceSessionCredential, Error>,
        ledBy leader: UUID
    ) {
        guard sessionMintLeader == leader else { return }
        sessionMintLeader = nil
        let waiters = Array(sessionMintWaiters.values)
        sessionMintWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    // A managed token never enters the recovery journal. Retire a staged file
    // before dispatch and let the token leave scope before proof or fallback.
    private func managedClaim(
        source: BrewMDMEnrollmentConfiguration.TokenSource,
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        let token: Data?
        switch source {
        case .profile:
            token = managedEnrollmentToken(configuration.origin.url.absoluteString)
        case .file:
            token = try preauthorisationConsumer.consume()
            if let token { try preauthorisationConsumer.remove(token) }
        }
        guard let token else { throw BrewMDMEnrollmentCustodyError.enrollmentFailed }
        return try await enrollmentStarter.beginManaged(
            configuration: configuration, signingKey: signingKey, token: token
        )
    }

    private func managedEnrollment(
        source: BrewMDMEnrollmentConfiguration.TokenSource,
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> EnrollmentResult? {
        guard configuration.instanceId == nil, configuration.authorizationId == nil,
              try transitionJournal?.read() == nil
        else { throw BrewMDMEnrollmentCustodyError.bindingConflict }
        guard !attemptedManagedEnrollment else { return nil }
        attemptedManagedEnrollment = true
        do {
            let pending = try await managedClaim(source: source, configuration: configuration, signingKey: signingKey)
            try await pending.provePreapproval()
            return try await pending.complete()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    // The loop keeps one pending capability alive across every bounded retry.
    // swiftlint:disable:next function_body_length
    private func enroll(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        preAuthorization initialPreAuthorization: Data?,
        retainedPreAuthorization: Data?,
        startInteractive: Bool = false
    ) async throws -> EnrollmentResult {
        if let source = configuration.enrollmentTokenSource,
           let result = try await managedEnrollment(source: source, configuration: configuration, signingKey: signingKey) {
            return result
        }
        var hasPresentedLocator = false
        // Consecutive enrolment errors in this run; the run's end resets it.
        var errorFailures = 0
        var preAuthorization = initialPreAuthorization
        var useInteractiveFallback = startInteractive
        while true {
            try Task.checkCancellation()
            var pending: any BrewMDMPendingEnrollment
            do {
                if useInteractiveFallback || configuration.enrollmentTokenSource != nil {
                    pending = try await enrollmentStarter.beginInteractive(
                        configuration: configuration,
                        signingKey: signingKey
                    )
                    useInteractiveFallback = false
                } else {
                    pending = try await enrollmentStarter.begin(
                        configuration: configuration,
                        signingKey: signingKey,
                        preAuthorization: preAuthorization,
                        resuming: try transitionJournal?.read()
                    )
                }
                if let retainedPreAuthorization {
                    try preauthorisationConsumer.remove(retainedPreAuthorization)
                }
                preAuthorization = nil
            } catch is CancellationError {
                throw CancellationError()
            } catch PreauthorisedEnrollmentError.refused {
                try lifecycleBoundary("terminal-durable")
                if let retainedPreAuthorization {
                    try lifecycleBoundary("before-capability-removal")
                    try preauthorisationConsumer.remove(retainedPreAuthorization)
                    try lifecycleBoundary("after-capability-removal")
                }
                try lifecycleBoundary("before-journal-removal")
                try transitionJournal?.removeAfterTerminal()
                try lifecycleBoundary("after-journal-removal")
                try lifecycleBoundary("before-helper-release")
                try await enrollmentStarter.releasePreauthorisedBindingAfterTerminal()
                try lifecycleBoundary("after-helper-release")
                pending = try await enrollmentStarter.beginInteractive(
                    configuration: configuration,
                    signingKey: signingKey
                )
                preAuthorization = nil
            } catch {
                logger.record(.init(
                    component: .daemon,
                    event: .enrollmentRefused,
                    cause: Self.logCause(error)
                ))
                errorFailures += 1
                try await errorRetryDelay(failureOrdinal: errorFailures)
                continue
            }

            if let presentation = pending.approvalPresentation() {
                statusUpdater.update(try BrewMDMDaemonStatusSnapshot.awaitingApproval(
                    verificationURI: presentation.verificationURI.absoluteString,
                    locatorCode: presentation.locatorCode,
                    expiresAt: presentation.expiresAt,
                    locatorRotated: hasPresentedLocator
                ))
                logger.record(.init(component: .daemon, event: .enrollmentChallengePresented))
                hasPresentedLocator = true
            } else {
                statusUpdater.update(BrewMDMDaemonStatusSnapshot(
                    state: .starting,
                    enrollmentApprovalSource: .organisationalAuthorisation
                ))
            }

            guard try await provePreapproval(pending) else {
                errorFailures += 1
                try await errorRetryDelay(failureOrdinal: errorFailures)
                continue
            }

            var blockedCompletionFailures = 0
            while true {
                let result: EnrollmentResult
                do {
                    result = try await pending.complete()
                } catch let error as EnrollmentTransportError
                    where error == .blocked(.activeNameConflict)
                {
                    blockedCompletionFailures += 1
                    logger.record(.init(
                        component: .daemon,
                        event: .enrollmentRefused,
                        cause: Self.logCause(error)
                    ))
                    try await blockedEnrollmentRetryDelay(blockedCompletionFailures)
                    continue
                } catch let error as EnrollmentTransportError
                    where error == .retryable(.completion)
                {
                    logger.record(.init(
                        component: .daemon,
                        event: .enrollmentRefused,
                        cause: Self.logCause(error)
                    ))
                    errorFailures += 1
                    try await errorRetryDelay(failureOrdinal: errorFailures)
                    continue
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    logger.record(.init(
                        component: .daemon,
                        event: .enrollmentRefused,
                        cause: Self.logCause(error)
                    ))
                    errorFailures += 1
                    try await errorRetryDelay(failureOrdinal: errorFailures)
                    break
                }

                return result
            }
        }
    }

    // Once the server has completed a claim, local persistence failures must
    // not start a second enrolment.
    private func finishEnrollment(
        _ result: EnrollmentResult,
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        fingerprint: Data
    ) async throws {
        guard result.platformPrefix == (try EnrollmentPlatformPrefixBinding.currentMacOSAuthority()) else {
            throw BrewMDMEnrollmentCustodyError.bindingConflict
        }
        let binding = try BrewMDMEnrollmentBinding(
            origin: configuration.origin.url.absoluteString,
            instanceID: result.receipt.instanceId,
            deviceID: result.receipt.deviceId,
            keyID: result.receipt.keyId,
            keyFingerprint: fingerprint,
            deviceAuthorityVersion: result.receipt.deviceAuthorityVersion,
            expectedPolicyKeyEpoch: result.receipt.expectedPolicyKeyEpoch,
            platform: result.platformPrefix.platform,
            homebrewPrefix: result.platformPrefix.homebrewPrefix,
            approvalProvenance: result.approvalProvenance
        )
        try lifecycleBoundary("before-binding")
        try await persistBinding(binding, signingKey: signingKey)
        try lifecycleBoundary("after-binding")
        if configuration.enrollmentTokenSource == nil, result.approvalProvenance == .organisationalAuthorisation {
            try transitionJournal?.removeAfterTerminal()
        }
        if let session = result.sessionCredential {
            rememberSession(session, binding: binding)
        } else {
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .starting))
            let credential = try await mintSession(binding: binding, signingKey: signingKey)
            rememberSession(credential, binding: binding)
        }
    }

    private static func statusApprovalSource(
        _ provenance: EnrollmentApprovalProvenance
    ) -> BrewMDMEnrollmentApprovalSource {
        switch provenance {
        case .interactive: .interactive
        case .organisationalAuthorisation: .organisationalAuthorisation
        }
    }

    private func persistBinding(
        _ binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws {
        let publicKey = try await signingKey.publicKeyX963()
        while true {
            do {
                let signature = try await signingKey.sign(
                    bindingStore.signingMessage(for: binding),
                    purpose: .deviceEnrollmentCommitmentV1
                )
                try bindingStore.persist(
                    binding,
                    signature: signature,
                    verifyingWith: publicKey
                )
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch BrewMDMEnrollmentBindingError.persistence {
                do {
                    let published = try bindingStore.read(
                        verifyingWith: publicKey
                    )
                    guard published == binding else {
                        throw BrewMDMEnrollmentBindingError.conflict
                    }
                    return
                } catch BrewMDMEnrollmentBindingError.absent {
                    try await pollDelay()
                }
            }
        }
    }

    private static func requireCurrentPlatformPrefix(
        _ binding: BrewMDMEnrollmentBinding
    ) throws {
        guard try binding.validatedPlatformPrefix()
            == EnrollmentPlatformPrefixBinding.currentMacOSAuthority()
        else {
            throw BrewMDMEnrollmentCustodyError.bindingConflict
        }
    }

    private func provePreapproval(_ pending: any BrewMDMPendingEnrollment) async throws -> Bool {
        var retryableFailures = 0
        while true {
            do {
                try await pending.provePreapproval()
                return true
            } catch let error as EnrollmentTransportError
                where error == .retryable(.preapproval)
            {
                logger.record(.init(
                    component: .daemon,
                    event: .enrollmentRefused,
                    cause: Self.logCause(error)
                ))
                retryableFailures += 1
                try await errorRetryDelay(failureOrdinal: retryableFailures)
            } catch let error as EnrollmentTransportError
                where error == .preapprovalOutcomeUnknown
            {
                logger.record(.init(
                    component: .daemon,
                    event: .enrollmentRefused,
                    cause: Self.logCause(error)
                ))
                return true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.record(.init(
                    component: .daemon,
                    event: .enrollmentRefused,
                    cause: Self.logCause(error)
                ))
                return false
            }
        }
    }

    /// The fixed interval for waits that are not server errors (a local binding
    /// persistence retry). Every server error path backs off through
    /// `errorRetryDelay` instead.
    private func pollDelay() async throws {
        try await sleep(UInt64(
            DeviceAuthenticationV2Limits.interactiveClaimApprovalPollIntervalSeconds
        ))
    }

    /// Waits `min(cap, base * 2^(ordinal - 1))` with full jitter, never less than a
    /// server `Retry-After`. The base and cap are the pinned operation transport
    /// retry bounds until the protocol carries enrolment-specific ones. The wait
    /// is at least one second so a zero draw cannot spin.
    private func errorRetryDelay(
        failureOrdinal: Int,
        retryAfter: DeviceSessionRetryAfter? = nil
    ) async throws {
        let cap = OperationTransportLimitsV1.retryMaximumSeconds
        let doublings = UInt64(min(max(failureOrdinal - 1, 0), 63))
        let grown = OperationTransportLimitsV1.retryBaseSeconds
            .multipliedReportingOverflow(by: UInt64(1) << doublings)
        let ceiling = min(cap, grown.overflow ? cap : grown.partialValue)
        let jittered = max(1, min(jitter(ceiling), ceiling))
        try await sleep(max(jittered, retryAfter?.delaySeconds ?? 0))
    }

    private func blockedEnrollmentRetryDelay(_ failureOrdinal: Int) async throws {
        let delays: [UInt64] = [30, 60, 120, 240, 480, 600]
        let index = min(max(failureOrdinal - 1, 0), delays.count - 1)
        try await sleep(delays[index])
    }

    private func mintSession(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        var retryableFailures = 0
        var errorFailures = 0
        while true {
            do {
                return try await sessionMinter.mint(
                    binding: binding,
                    signingKey: signingKey
                )
            } catch let error as DeviceSessionAcquisitionError {
                switch error {
                case .retryable(let retryAfter):
                    retryableFailures += 1
                    logger.record(.init(
                        component: .daemon,
                        event: retryableFailures == 1
                            ? .sessionRetryScheduled
                            : .enrollmentRefused,
                        cause: retryableFailures == 1
                            ? .sessionTransient
                            : .sessionPersistent
                    ))
                    errorFailures += 1
                    try await errorRetryDelay(
                        failureOrdinal: errorFailures,
                        retryAfter: retryAfter
                    )
                case .terminal:
                    throw error
                case .cancelled:
                    throw CancellationError()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.record(.init(
                    component: .daemon,
                    event: .enrollmentRefused,
                    cause: .sessionUnavailable
                ))
                errorFailures += 1
                try await errorRetryDelay(failureOrdinal: errorFailures)
            }
        }
    }

    private static func fingerprint(
        _ signingKey: any DeviceIdentitySigningKey
    ) async throws -> Data {
        let publicKey = try await signingKey.publicKeyX963()
        guard publicKey.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              publicKey.first == 0x04,
              (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil
        else {
            throw BrewMDMEnrollmentCustodyError.keyUnavailable
        }
        return Data(SHA256.hash(data: publicKey))
    }

    private static func logCause(_ error: any Error) -> BrewMDMEndpointLogCause {
        if let transportError = error as? EnrollmentTransportError {
            return switch transportError {
            case .invalidInput: .enrollmentInvalidInput
            case .terminal: .enrollmentTerminal
            case .splitOriginInteractiveClaimNotFound: .enrollmentSplitOriginClaimNotFound
            case .cancelled: .cancelled
            case .retryable(.preapproval): .enrollmentRetryablePreapproval
            case .retryable(.completion): .enrollmentRetryableCompletion
            case .blocked(.activeNameConflict): .enrollmentActiveNameConflict
            case .preapprovalOutcomeUnknown: .enrollmentPreapprovalOutcomeUnknown
            case .concurrentAction: .enrollmentConcurrentAction
            }
        }
        if let sessionError = error as? DeviceSessionAcquisitionError {
            return switch sessionError {
            case .retryable: .sessionPersistent
            case .terminal: .sessionTerminal
            case .cancelled: .cancelled
            }
        }
        return switch error as? BrewMDMEnrollmentCustodyError {
        case .concurrentRun: .concurrentRun
        case .bindingConflict: .bindingConflict
        case .keyUnavailable: .keyUnavailable
        case .enrollmentFailed: .enrollmentFailed
        case .sessionUnavailable: .sessionUnavailable
        case nil:
            error is CancellationError ? .cancelled : .enrollmentFailed
        }
    }
}

extension BrewMDMEnrollmentCustodian {
    private struct ScriptBootstrapContext: Sendable {
        let authority: ScriptReplayBootstrapAuthority
        let binding: BrewMDMEnrollmentBinding
        let session: DeviceSessionCredential
    }

    /// Passive until a reviewed transport and admission composition bind this result to the current enrolment.
    package func reconcileScriptReplayBootstrap<Port: ScriptReplayBootstrapReconciling>(
        using port: Port
    ) async throws -> ScriptReplayBootstrapAcknowledgement {
        guard !scriptBootstrapInProgress else { throw ScriptReplayBootstrapError.retry }
        scriptBootstrapInProgress = true
        defer {
            scriptBootstrapGeneration = nil
            scriptBootstrapInProgress = false
        }
        // Retry the entire decision once after movement, contention or an ambiguous reply.
        for _ in 0..<2 {
            try Task.checkCancellation()
            do {
                return try await reconcileScriptReplayOnce(using: port)
            } catch ScriptReplayBootstrapError.retry {
                continue
            }
        }
        throw ScriptReplayBootstrapError.retry
    }

    private func reconcileScriptReplayOnce<Port: ScriptReplayBootstrapReconciling>(
        using port: Port
    ) async throws -> ScriptReplayBootstrapAcknowledgement {
        let session = try await acquireSession()
        guard activeSession === session, let binding = activeSessionBinding else {
            throw ScriptReplayBootstrapError.retry
        }
        let generation = UUID()
        scriptBootstrapGeneration = generation
        let authority = ScriptReplayBootstrapAuthority(
            origin: binding.origin, instanceID: binding.instanceID, deviceID: binding.deviceID,
            generation: generation
        )
        let context = ScriptBootstrapContext(authority: authority, binding: binding, session: session)
        try await withScriptBootstrapBinding(context) { _, _ in }
        try requireScriptBootstrapContext(context)
        let inspection = try await scriptBootstrapRequest {
            try await port.inspect(authority: authority, session: session)
        }
        try requireScriptBootstrapContext(context)
        guard inspection.authority == authority else { throw ScriptReplayBootstrapError.refused }
        return try await finishScriptBootstrap(inspection.disposition, context: context, using: port)
    }

    private func finishScriptBootstrap<Port: ScriptReplayBootstrapReconciling>(
        _ disposition: ScriptReplayBootstrapDisposition<Port.Fence>,
        context: ScriptBootstrapContext, using port: Port
    ) async throws -> ScriptReplayBootstrapAcknowledgement {
        let operation: ScriptReplayBootstrapStorage.Operation
        let fence: Port.Fence?
        switch disposition {
        case .pending(let committedInspection):
            operation = .preparePending
            fence = committedInspection
        case .eligible(let publicationID, let recoveryFence):
            operation = .validate(publicationID: publicationID)
            fence = recoveryFence
        case .refused, .unknown:
            try await recheckScriptBootstrapBinding(context)
            throw ScriptReplayBootstrapError.refused
        }
        let publicationID = try await checkScriptBootstrapStorage(operation, context: context, using: port)
        let proposal = ScriptReplayBootstrapAcknowledgement(authority: context.authority, publicationID: publicationID)
        try requireScriptBootstrapContext(context)
        guard let fence else { return proposal }
        let committed = try await scriptBootstrapRequest(acknowledging: context) {
            try await port.acknowledge(fence, proposal: proposal, session: context.session)
        }
        try requireScriptBootstrapContext(context)
        guard committed == proposal else { throw ScriptReplayBootstrapError.refused }
        // Compare the same verified binding/session again and read back the committed publication.
        _ = try await checkScriptBootstrapStorage(.validate(publicationID: publicationID), context: context, using: port)
        try requireScriptBootstrapContext(context)
        return committed
    }

    private func checkScriptBootstrapStorage<Port: ScriptReplayBootstrapReconciling>(
        _ operation: ScriptReplayBootstrapStorage.Operation,
        context: ScriptBootstrapContext, using port: Port
    ) async throws -> String {
        do {
            return try await withScriptBootstrapBinding(context) { binding, directory in
                try ScriptReplayBootstrapStorage.reconcile(
                    operation, directory: directory, origin: binding.origin,
                    instanceID: binding.instanceID, deviceID: binding.deviceID
                )
            }
        } catch let reason as ScriptReplayBootstrapStorage.Refusal {
            try requireScriptBootstrapContext(context)
            // Report best effort after releasing both locks. The local failure stays a refusal
            // even offline, but only for the binding that was checked.
            try? await port.refuse(reason, authority: context.authority, session: context.session)
            try await recheckScriptBootstrapBinding(context)
            throw ScriptReplayBootstrapError.history(reason)
        }
    }

    // Recheck the original signed binding after the port has returned, without touching its ledger.
    private func recheckScriptBootstrapBinding(_ context: ScriptBootstrapContext) async throws {
        try requireScriptBootstrapContext(context)
        try await withScriptBootstrapBinding(context) { _, _ in }
        try requireScriptBootstrapContext(context)
    }

    private func withScriptBootstrapBinding<Value: Sendable>(
        _ context: ScriptBootstrapContext,
        _ check: (BrewMDMEnrollmentBinding, String) throws -> Value
    ) async throws -> Value {
        guard let disk = bindingStore as? DarwinBrewMDMEnrollmentBindingStore else {
            throw ScriptReplayBootstrapError.refused
        }
        let signingKey = try await keyProvider.loadOrCreateSigningKey()
        let publicKey = try await signingKey.publicKeyX963()
        try requireScriptBootstrapContext(context)
        do {
            return try disk.withScriptBootstrapBinding(verifyingWith: publicKey) { binding, directory in
                let configured = try readConfiguration()
                guard binding == context.binding,
                      (try? Self.boundOrigin(of: binding, configured: configured)) != nil,
                      binding.keyFingerprint == Data(SHA256.hash(data: publicKey)) else {
                    throw ScriptReplayBootstrapError.retry
                }
                try Self.requireCurrentPlatformPrefix(binding)
                return try check(binding, directory)
            }
        } catch let reason as ScriptReplayBootstrapStorage.Refusal {
            throw reason
        } catch {
            throw ScriptReplayBootstrapError.retry
        }
    }

    private func requireScriptBootstrapContext(_ context: ScriptBootstrapContext) throws {
        try Task.checkCancellation()
        guard runState == .established, scriptBootstrapGeneration == context.authority.generation,
              activeSession === context.session, activeSessionBinding == context.binding else {
            throw ScriptReplayBootstrapError.retry
        }
    }

    private func scriptBootstrapRequest<Value: Sendable>(
        acknowledging context: ScriptBootstrapContext? = nil,
        _ request: () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        do {
            return try await request()
        } catch is CancellationError {
            throw CancellationError()
        } catch ScriptReplayBootstrapError.refused {
            guard let context else { throw ScriptReplayBootstrapError.retry }
            try await recheckScriptBootstrapBinding(context)
            throw ScriptReplayBootstrapError.refused
        } catch {
            throw ScriptReplayBootstrapError.retry
        }
    }
}
