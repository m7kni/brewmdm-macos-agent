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

package enum BrewMDMEnrollmentCustodyError: Error, Equatable, Sendable {
    case concurrentRun
    case bindingConflict
    case keyUnavailable
    case enrollmentFailed
    case sessionUnavailable
}

package protocol BrewMDMPendingEnrollment: Sendable {
    var presentation: EnrollmentPresentation { get }
    func provePreapproval() async throws
    func complete() async throws -> EnrollmentResult
}

extension PendingEnrollmentCapability: BrewMDMPendingEnrollment {}

package protocol BrewMDMEnrollmentStarting: Sendable {
    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment
}

package struct ProductionBrewMDMEnrollmentStarter: BrewMDMEnrollmentStarting {
    package init() {}

    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        let client = InteractiveDeviceEnrollmentClient(
            origin: configuration.origin,
            signingKey: signingKey,
            unixSeconds: {
                let seconds = Date().timeIntervalSince1970
                return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
            },
            idempotencyKey: { UUID().uuidString.lowercased() }
        )
        return try await client.begin(
            proposedDeviceName: configuration.proposedDeviceName,
            proposedPlacement: configuration.proposedPlacement
        )
    }
}

package protocol BrewMDMDeviceSessionMinting: Sendable {
    func mint(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential
}

package struct ProductionBrewMDMDeviceSessionMinter: BrewMDMDeviceSessionMinting {
    package init() {}

    package func mint(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        guard let origin = URL(string: binding.origin), origin.absoluteString == binding.origin else {
            throw BrewMDMEnrollmentCustodyError.bindingConflict
        }
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
        let client = DeviceSessionClient(
            instanceId: binding.instanceID,
            deviceId: binding.deviceID,
            keyId: binding.keyID,
            proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
            transport: transport,
            idempotencyKey: { UUID().uuidString.lowercased() }
        )
        return try await client.acquireSession()
    }
}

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
                    endpointLogStream: self.snapshot.endpointLogStream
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
                endpointLogStream: snapshot.endpointLogStream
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
                endpointLogStream: snapshot.endpointLogStream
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
                endpointLogStream: snapshot.endpointLogStream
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
                endpointLogStream: snapshot.endpointLogStream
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
                endpointLogStream: snapshot.endpointLogStream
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
            endpointLogStream: endpointLogStream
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
                endpointLogStream: stored.endpointLogStream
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
        return try? BrewMDMDaemonOperationSummary(presentationID: entry.presentationID, operation: operation, targetKind: targetKind, targetIdentity: entry.targetIdentity, state: state, finishedAt: entry.finishedAt)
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
    private enum RunState {
        case idle
        case running
        case established
    }

    private let configurationReader: any BrewMDMEnrollmentConfigurationReading
    private let keyProvider: any DeviceIdentityKeyProvider
    private let enrollmentStarter: any BrewMDMEnrollmentStarting
    private let bindingStore: any BrewMDMEnrollmentBindingStoring
    private let sessionMinter: any BrewMDMDeviceSessionMinting
    private let statusUpdater: any BrewMDMDaemonStatusUpdating
    private let logger: any BrewMDMEndpointLogging
    private let sleep: @Sendable (UInt64) async throws -> Void
    private let now: @Sendable () -> UInt64
    private var runState = RunState.idle
    /// Cached across every consumer. `didSet` keeps the freshness stamp attached
    /// to the credential rather than to the several places that assign it, so a
    /// new assignment site cannot forget to stamp one and silently reintroduce
    /// an ageless cache.
    private var activeSession: DeviceSessionCredential? {
        didSet {
            activeSessionLastHandedOutAt = activeSession == nil ? nil : now()
        }
    }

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
        bindingStore: any BrewMDMEnrollmentBindingStoring,
        sessionMinter: any BrewMDMDeviceSessionMinting,
        statusUpdater: any BrewMDMDaemonStatusUpdating,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger(),
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        now: @escaping @Sendable () -> UInt64 = {
            UInt64(Date().timeIntervalSince1970.rounded(.down))
        }
    ) {
        self.configurationReader = configurationReader
        self.keyProvider = keyProvider
        self.enrollmentStarter = enrollmentStarter
        self.bindingStore = bindingStore
        self.sessionMinter = sessionMinter
        self.statusUpdater = statusUpdater
        self.logger = logger
        self.sleep = sleep
        self.now = now
    }

    package func establishSession() async throws {
        guard runState == .idle else {
            logger.record(.init(
                component: .daemon,
                event: .enrollmentRefused,
                cause: .concurrentRun
            ))
            throw BrewMDMEnrollmentCustodyError.concurrentRun
        }
        logger.record(.init(component: .daemon, event: .enrollmentAttempt))
        runState = .running
        do {
            let configuration = try configurationReader.read()
            let signingKey: any DeviceIdentitySigningKey
            do {
                signingKey = try await keyProvider.loadOrCreateSigningKey()
            } catch {
                throw BrewMDMEnrollmentCustodyError.keyUnavailable
            }
            let fingerprint = try await Self.fingerprint(signingKey)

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
                activeSession = try await mintSession(
                    binding: binding,
                    signingKey: signingKey
                )
                runState = .established
                statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
                logger.record(.init(component: .daemon, event: .sessionEstablished))
                return
            } catch BrewMDMEnrollmentBindingError.absent {
                // The daemon owns a new memory-only interactive claim below.
            }

            try await enroll(
                configuration: configuration,
                signingKey: signingKey,
                fingerprint: fingerprint
            )
            runState = .established
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
            logger.record(.init(component: .daemon, event: .sessionEstablished))
        } catch is CancellationError {
            runState = .idle
            throw CancellationError()
        } catch {
            runState = .idle
            activeSession = nil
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
        guard runState == .established else {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
        do {
            let configuration = try configurationReader.read()
            let signingKey = try await keyProvider.loadOrCreateSigningKey()
            let binding = try bindingStore.read(
                verifyingWith: try await signingKey.publicKeyX963()
            )
            try Self.requireCurrentPlatformPrefix(binding)
            guard binding.origin == configuration.origin.url.absoluteString,
                  binding.keyFingerprint == (try await Self.fingerprint(signingKey))
            else {
                throw BrewMDMEnrollmentCustodyError.bindingConflict
            }
            return configuration.origin.url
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
            let configuration = try configurationReader.read()
            let signingKey = try await keyProvider.loadOrCreateSigningKey()
            let binding = try bindingStore.read(
                verifyingWith: try await signingKey.publicKeyX963()
            )
            try Self.requireCurrentPlatformPrefix(binding)
            guard binding.origin == configuration.origin.url.absoluteString,
                  binding.keyFingerprint == (try await Self.fingerprint(signingKey))
            else {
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

    private func enroll(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        fingerprint: Data
    ) async throws {
        var hasPresentedLocator = false
        while true {
            try Task.checkCancellation()
            let pending: any BrewMDMPendingEnrollment
            do {
                pending = try await enrollmentStarter.begin(
                    configuration: configuration,
                    signingKey: signingKey
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.record(.init(
                    component: .daemon,
                    event: .enrollmentRefused,
                    cause: Self.logCause(error)
                ))
                try await pollDelay()
                continue
            }

            statusUpdater.update(try BrewMDMDaemonStatusSnapshot.awaitingApproval(
                verificationURI: pending.presentation.verificationURI.absoluteString,
                locatorCode: pending.presentation.locatorCode,
                expiresAt: pending.presentation.expiresAt,
                locatorRotated: hasPresentedLocator
            ))
            logger.record(.init(component: .daemon, event: .enrollmentChallengePresented))
            hasPresentedLocator = true

            guard try await provePreapproval(pending) else {
                try await pollDelay()
                continue
            }

            while true {
                let result: EnrollmentResult
                do {
                    result = try await pending.complete()
                } catch let error as EnrollmentTransportError
                    where error == .retryable(.completion)
                {
                    logger.record(.init(
                        component: .daemon,
                        event: .enrollmentRefused,
                        cause: Self.logCause(error)
                    ))
                    try await pollDelay()
                    continue
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    logger.record(.init(
                        component: .daemon,
                        event: .enrollmentRefused,
                        cause: Self.logCause(error)
                    ))
                    try await pollDelay()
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
                    keyFingerprint: fingerprint,
                    deviceAuthorityVersion: result.receipt.deviceAuthorityVersion,
                    expectedPolicyKeyEpoch: result.receipt.expectedPolicyKeyEpoch,
                    platform: result.platformPrefix.platform,
                    homebrewPrefix: result.platformPrefix.homebrewPrefix
                )
                try await persistBinding(binding, signingKey: signingKey)
                if let session = result.sessionCredential {
                    activeSession = session
                } else {
                    statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .starting))
                    activeSession = try await mintSession(
                        binding: binding,
                        signingKey: signingKey
                    )
                }
                return
            }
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
                try await pollDelay()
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

    private func pollDelay() async throws {
        try await sleep(UInt64(
            DeviceAuthenticationV2Limits.interactiveClaimApprovalPollIntervalSeconds
        ))
    }

    private func mintSession(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        var retryableFailures = 0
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
                    try await sessionRetryDelay(retryAfter)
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
                try await pollDelay()
            }
        }
    }

    private func sessionRetryDelay(_ retryAfter: DeviceSessionRetryAfter?) async throws {
        let pollInterval = UInt64(
            DeviceAuthenticationV2Limits.interactiveClaimApprovalPollIntervalSeconds
        )
        try await sleep(max(pollInterval, retryAfter?.delaySeconds ?? 0))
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
            case .cancelled: .cancelled
            case .retryable(.preapproval): .enrollmentRetryablePreapproval
            case .retryable(.completion): .enrollmentRetryableCompletion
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
