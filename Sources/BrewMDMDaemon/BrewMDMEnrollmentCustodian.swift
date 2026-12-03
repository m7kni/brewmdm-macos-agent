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
    private let endpointLogStatusStore: BrewMDMEndpointLogStatusStore?
    private var restartEndpointLogStatus: BrewMDMDaemonEndpointLogStreamStatus?
    private var endpointLogBootstrapResolved: Bool
    private var snapshot = BrewMDMDaemonStatusSnapshot(state: .starting)

    package init(
        operationProjection: @escaping @Sendable () -> BrewMDMDaemonOperationProjection?
            = BrewMDMDaemonOperationProjection.readFromJournal,
        endpointLogStatusStore: BrewMDMEndpointLogStatusStore? = nil
    ) {
        self.operationProjection = operationProjection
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
                        ?? self.snapshot.enrollmentApprovalSource
                  )
            else {
                self.snapshot = snapshot
                return
            }
            self.snapshot = merged
        }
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
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource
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
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource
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
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource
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
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource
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
                enrollmentApprovalSource: snapshot.enrollmentApprovalSource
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
            enrollmentApprovalSource: snapshot.enrollmentApprovalSource
        )
    }

    package func daemonStatus() -> BrewMDMDaemonStatusSnapshot {
        let stored = lock.withLock { snapshot }
        guard stored.state != .awaitingApproval,
              let operations = operationProjection(),
              let projected = try? BrewMDMDaemonStatusSnapshot.status(
                state: stored.state,
                blockingReason: stored.blockingReason,
                lastCheckInAt: [stored.lastCheckInAt, operations.lastCheckInAt]
                    .compactMap { $0 }
                    .max(),
                compliance: stored.compliance,
                complianceOutcome: stored.complianceOutcome,
                activeOperation: operations.active,
                recentOperation: operations.recent,
                operationHistory: operations.history.filter(\.state.isTerminal),
                installedVersions: stored.installedVersions,
                administratorContact: stored.administratorContact,
                endpointLogStream: stored.endpointLogStream,
                enrollmentApprovalSource: stored.enrollmentApprovalSource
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

package actor BrewMDMEnrollmentCustodian: DeviceSessionAcquiring {
    // A local equality marker, not a wire value and not derived from the bearer.
    struct BindingScope: Equatable, Sendable {
        fileprivate let generation = UUID()
    }

    struct BoundSession: Sendable {
        let origin: URL
        let bindingScope: BindingScope
        let credential: DeviceSessionCredential

        fileprivate init(origin: URL, bindingScope: BindingScope, credential: DeviceSessionCredential) {
            self.origin = origin
            self.bindingScope = bindingScope
            self.credential = credential
        }
    }

    private struct EstablishedBinding: Sendable {
        let binding: BrewMDMEnrollmentBinding
        let scope = BindingScope()
    }

    private enum RunState {
        case idle
        case running
        case established(EstablishedBinding)
    }

    private struct SessionMint {
        let leader = UUID()
        let scope: BindingScope
        var waiters: [UUID: CheckedContinuation<BoundSession, Error>] = [:]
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
    /// Cached across every consumer. `didSet` keeps the freshness stamp attached
    /// to the credential rather than to the several places that assign it, so a
    /// new assignment site cannot forget to stamp one and silently reintroduce
    /// an ageless cache.
    private var activeSession: BoundSession? {
        didSet {
            activeSessionLastHandedOutAt = activeSession == nil ? nil : now()
        }
    }

    private let lifecycleBoundary: @Sendable (String) throws -> Void

    /// When the cached session was last handed to a consumer, which is also the
    /// last time the server's idle timer for it was touched -- a consumer that
    /// takes the credential is about to make a request with it.
    private var activeSessionLastHandedOutAt: UInt64?
    private var sessionMint: SessionMint?
    private var noticeViews: [UUID: NoticeViewLease] = [:]

    private struct NoticeViewLease {
        let scope: BindingScope
        let invalidate: @Sendable () -> Void
    }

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
    }

    package func establishSession() async throws {
        // Only a run in progress is refused. A retry after the startup released the
        // established session (a later startup step failed) must remint.
        if case .running = runState {
            logger.record(.init(
                component: .daemon,
                event: .enrollmentRefused,
                cause: .concurrentRun
            ))
            throw BrewMDMEnrollmentCustodyError.concurrentRun
        }
        logger.record(.init(component: .daemon, event: .enrollmentAttempt))
        discardSession(with: .retryable(retryAfter: nil))
        runState = .running
        discardNoticeViews()
        do {
            let configuration = try configurationReader.read()
            let signingKey: any DeviceIdentitySigningKey
            do {
                signingKey = try await keyProvider.loadOrCreateSigningKey()
            } catch {
                throw BrewMDMEnrollmentCustodyError.keyUnavailable
            }
            let publicKey = try await signingKey.publicKeyX963()
            let fingerprint = try Self.fingerprint(publicKey)
            let preAuthorization = try preauthorisationConsumer.consume()
            let durableTransition = try transitionJournal?.read()
            var resumeWithInteractiveFallback = false
            do {
                let binding = try bindingStore.read(verifyingWith: publicKey)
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
                if durableTransition?.phase == .enrolled {
                    try transitionJournal?.removeAfterTerminal()
                }
                let credential = try await mintSession(binding: binding, signingKey: signingKey)
                try publishEstablishedSession(
                    credential, binding: binding, origin: configuration.origin.url, publicKey: publicKey
                )
                statusUpdater.update(BrewMDMDaemonStatusSnapshot(
                    state: .enrolled,
                    enrollmentApprovalSource: Self.statusApprovalSource(
                        binding.approvalProvenance
                    )
                ))
                logger.record(.init(component: .daemon, event: .sessionEstablished))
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

            let approvalProvenance = try await enroll(
                configuration: configuration,
                signingKey: signingKey,
                publicKeyMaterial: (fingerprint: fingerprint, bytes: publicKey),
                preAuthorization: durableTransition == nil
                    || durableTransition?.phase == .bindingMayHaveDispatched
                    ? preAuthorization
                    : nil,
                retainedPreAuthorization: preAuthorization,
                startInteractive: resumeWithInteractiveFallback
            )
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(
                state: .enrolled,
                enrollmentApprovalSource: Self.statusApprovalSource(approvalProvenance)
            ))
            logger.record(.init(component: .daemon, event: .sessionEstablished))
        } catch is CancellationError {
            runState = .idle
            discardSession(with: .cancelled)
            throw CancellationError()
        } catch {
            runState = .idle
            discardSession(with: .retryable(retryAfter: nil))
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .failedClosed))
            logger.record(.init(
                component: .daemon,
                event: .enrollmentRefused,
                cause: Self.logCause(error)
            ))
            throw error
        }
    }

    package func hasActiveSession() -> Bool {
        activeSession != nil
    }

    package func releaseEstablishedSession() {
        activeSession = nil
    }

    private func discardSession(with refusal: DeviceSessionAcquisitionError) {
        activeSession = nil
        if let flight = sessionMint {
            finishSharedSessionMint(.failure(refusal), ledBy: flight.leader)
        }
    }

    package func invalidateSession(rejectedCredential: DeviceSessionCredential) async {
        guard activeSession?.credential === rejectedCredential else { return }
        activeSession = nil
    }

    private func publishEstablishedSession(
        _ credential: DeviceSessionCredential,
        binding: BrewMDMEnrollmentBinding,
        origin: URL,
        publicKey: Data
    ) throws {
        try Task.checkCancellation()
        // Losing a previously verified binding while the mint was in flight is
        // not the pre-enrolment `.absent` case. Never start a new claim here.
        guard (try? bindingStore.read(verifyingWith: publicKey)) == binding else {
            throw BrewMDMEnrollmentCustodyError.bindingConflict
        }
        let established = EstablishedBinding(binding: binding)
        activeSession = BoundSession(
            origin: origin, bindingScope: established.scope, credential: credential
        )
        runState = .established(established)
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

    private func reusableSession(for scope: BindingScope) -> BoundSession? {
        guard let session = activeSession, session.bindingScope == scope,
              let handedOut = activeSessionLastHandedOutAt else {
            return nil
        }
        let elapsed = now().subtractingReportingOverflow(handedOut)
        guard !elapsed.overflow, elapsed.partialValue < Self.sessionReuseWindowSeconds else {
            // Treat an aged-out cache as absent rather than handing out a
            // credential the server has probably already dropped.
            activeSession = nil
            return nil
        }
        activeSessionLastHandedOutAt = now()
        return session
    }

    package func reportingOrigin() async throws -> URL {
        let context = try await verifiedSessionContext()
        return context.origin
    }

    package func acquireSession() async throws -> DeviceSessionCredential {
        try await acquireBoundSession().credential
    }

    /// For the daemon only. Reject an earlier view's scope before requesting a mint.
    func acquireBoundSession(for expectedScope: BindingScope? = nil) async throws -> BoundSession {
        let context = try await verifiedSessionContext(for: expectedScope)
        let scope = context.established.scope
        if let session = reusableSession(for: scope) {
            return session
        }
        do {
            let session = try await sharedSessionMint(context)
            try Task.checkCancellation()
            // A follower may resume after another caller has changed custody.
            _ = try verifyBinding(context.established, publicKey: context.publicKey)
            guard session.bindingScope == scope else { throw DeviceSessionAcquisitionError.terminal }
            return session
        } catch {
            throw Self.sessionAcquisitionError(error)
        }
    }

    private struct VerifiedSessionContext: Sendable {
        let established: EstablishedBinding
        let origin: URL
        let signingKey: any DeviceIdentitySigningKey
        let publicKey: Data
    }

    private func verifiedSessionContext(
        for expectedScope: BindingScope? = nil
    ) async throws -> VerifiedSessionContext {
        guard case .established(let established) = runState else {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
        guard expectedScope == nil || expectedScope == established.scope else {
            throw DeviceSessionAcquisitionError.terminal
        }
        do {
            let key = try await keyProvider.loadOrCreateSigningKey()
            let publicKey = try await key.publicKeyX963()
            try Task.checkCancellation()
            let origin = try verifyBinding(established, publicKey: publicKey)
            return VerifiedSessionContext(
                established: established, origin: origin, signingKey: key, publicKey: publicKey
            )
        } catch {
            throw Self.sessionAcquisitionError(error)
        }
    }

    private func verifyBinding(_ established: EstablishedBinding, publicKey: Data) throws -> URL {
        guard case .established(let current) = runState, current.scope == established.scope else {
            throw DeviceSessionAcquisitionError.terminal
        }
        do {
            let origin = try configurationReader.read().origin.url
            let binding = try bindingStore.read(verifyingWith: publicKey)
            try Self.requireCurrentPlatformPrefix(binding)
            guard binding == established.binding,
                  binding.origin == origin.absoluteString,
                  binding.keyFingerprint == (try Self.fingerprint(publicKey))
            else {
                throw BrewMDMEnrollmentCustodyError.bindingConflict
            }
            return origin
        } catch {
            let refusal = Self.sessionAcquisitionError(error)
            if refusal == .terminal {
                // Legacy transports retain their startup origin; do not retarget
                // an already running daemon. Only establishment can adopt a binding.
                runState = .idle
                discardSession(with: .terminal)
                discardNoticeViews()
            }
            throw refusal
        }
    }

    private static func sessionAcquisitionError(_ error: any Error) -> DeviceSessionAcquisitionError {
        if error is CancellationError { return .cancelled }
        if let refusal = error as? DeviceSessionAcquisitionError { return refusal }
        if (error as? BrewMDMEnrollmentCustodyError) == .bindingConflict { return .terminal }
        switch error as? BrewMDMEnrollmentBindingError {
        case .absent, .corrupt, .unsafeRecord:
            return .terminal
        default:
            return .retryable(retryAfter: nil)
        }
    }

    private func sharedSessionMint(_ context: VerifiedSessionContext) async throws -> BoundSession {
        let scope = context.established.scope
        guard case .established(let current) = runState, current.scope == scope else {
            throw DeviceSessionAcquisitionError.terminal
        }
        if let flight = sessionMint {
            guard flight.scope == scope else { throw DeviceSessionAcquisitionError.terminal }
            return try await waitForSharedSessionMint(ledBy: flight.leader)
        }
        let flight = SessionMint(scope: scope)
        sessionMint = flight
        let leader = flight.leader
        do {
            let credential = try await sessionMinter.mint(
                binding: context.established.binding,
                signingKey: context.signingKey
            )
            try Task.checkCancellation()
            guard sessionMint?.leader == leader else { throw DeviceSessionAcquisitionError.terminal }
            let origin = try verifyBinding(context.established, publicKey: context.publicKey)
            let session = BoundSession(origin: origin, bindingScope: scope, credential: credential)
            activeSession = session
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

    private func waitForSharedSessionMint(ledBy leader: UUID) async throws -> BoundSession {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard sessionMint?.leader == leader else {
                    continuation.resume(throwing: DeviceSessionAcquisitionError.retryable(retryAfter: nil))
                    return
                }
                sessionMint?.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelSharedSessionMintWaiter(waiterID) }
        }
    }

    private func cancelSharedSessionMintWaiter(_ waiterID: UUID) {
        sessionMint?.waiters.removeValue(forKey: waiterID)?.resume(throwing: CancellationError())
    }

    private func finishSharedSessionMint(
        _ result: Result<BoundSession, Error>,
        ledBy leader: UUID
    ) {
        guard let flight = sessionMint, flight.leader == leader else { return }
        sessionMint = nil
        for waiter in flight.waiters.values {
            waiter.resume(with: result)
        }
    }

    // The loop keeps one pending capability alive across every bounded retry.
    // swiftlint:disable:next function_body_length
    private func enroll(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        publicKeyMaterial: (fingerprint: Data, bytes: Data),
        preAuthorization initialPreAuthorization: Data?,
        retainedPreAuthorization: Data?,
        startInteractive: Bool = false
    ) async throws -> EnrollmentApprovalProvenance {
        var hasPresentedLocator = false
        // Consecutive enrolment errors in this run; the run's end resets it.
        var errorFailures = 0
        var preAuthorization = initialPreAuthorization
        var useInteractiveFallback = startInteractive
        while true {
            try Task.checkCancellation()
            var pending: any BrewMDMPendingEnrollment
            do {
                if useInteractiveFallback {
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

                guard result.platformPrefix
                    == (try EnrollmentPlatformPrefixBinding.currentMacOSAuthority())
                else {
                    throw BrewMDMEnrollmentCustodyError.bindingConflict
                }
                let binding = try BrewMDMEnrollmentBinding(
                    origin: configuration.origin.url.absoluteString,
                    instanceID: result.receipt.instanceId,
                    deviceID: result.receipt.deviceId,
                    keyID: result.receipt.keyId,
                    keyFingerprint: publicKeyMaterial.fingerprint,
                    deviceAuthorityVersion: result.receipt.deviceAuthorityVersion,
                    expectedPolicyKeyEpoch: result.receipt.expectedPolicyKeyEpoch,
                    platform: result.platformPrefix.platform,
                    homebrewPrefix: result.platformPrefix.homebrewPrefix,
                    approvalProvenance: result.approvalProvenance
                )
                try lifecycleBoundary("before-binding")
                try await persistBinding(binding, signingKey: signingKey)
                try lifecycleBoundary("after-binding")
                if result.approvalProvenance == .organisationalAuthorisation {
                    try transitionJournal?.removeAfterTerminal()
                }
                let credential: DeviceSessionCredential
                if let session = result.sessionCredential {
                    credential = session
                } else {
                    statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .starting))
                    credential = try await mintSession(binding: binding, signingKey: signingKey)
                }
                try publishEstablishedSession(
                    credential, binding: binding, origin: configuration.origin.url, publicKey: publicKeyMaterial.bytes
                )
                return result.approvalProvenance
            }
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

    private static func fingerprint(_ publicKey: Data) throws -> Data {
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
    /// Recheck the scope after a suspension without minting or touching the session cache.
    func verifyBindingScope(_ scope: BindingScope) async throws {
        _ = try await verifiedSessionContext(for: scope)
    }

    // One lease per admitted connection, never one per request. No content or
    // wire identifiers are retained by the custodian.
    func claimNoticeView(
        owner: UUID,
        isLive: @Sendable () -> Bool,
        invalidate: @escaping @Sendable () -> Void
    ) async throws -> BindingScope {
        let context = try await verifiedSessionContext(for: noticeViews[owner]?.scope)
        let scope = context.established.scope
        guard case .established(let current) = runState, current.scope == scope, isLive() else {
            throw DeviceSessionAcquisitionError.terminal
        }
        noticeViews[owner] = NoticeViewLease(scope: scope, invalidate: invalidate)
        return scope
    }

    func publishNoticeResult(
        owner: UUID, scope: BindingScope, publish: @Sendable () -> Void
    ) async throws {
        try await verifyBindingScope(scope)
        guard noticeViews[owner]?.scope == scope else {
            throw DeviceSessionAcquisitionError.terminal
        }
        // Publish on this turn, before another task can observe a different binding.
        publish()
    }

    func releaseNoticeView(owner: UUID) {
        noticeViews.removeValue(forKey: owner)
    }

    private func discardNoticeViews() {
        let leases = noticeViews.values
        noticeViews.removeAll()
        for lease in leases { lease.invalidate() }
    }
}
