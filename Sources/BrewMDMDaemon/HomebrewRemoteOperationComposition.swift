import BrewMDMDeviceIdentity
import BrewMDMEndpointUpdate
import BrewMDMInventoryCollector
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Foundation

package enum HomebrewRemoteOperationCompositionError: Error, Equatable, Sendable {
    case unavailable
}

package struct HomebrewInventoryCollectionLoggingBoundary: Sendable {
    private let logger: any BrewMDMEndpointLogging

    package init(logger: any BrewMDMEndpointLogging) {
        self.logger = logger
    }

    package func collect<Snapshot: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Snapshot
    ) async throws -> Snapshot {
        do {
            return try await operation()
        } catch {
            if let cause = homebrewInventoryCollectorLogCause(error) {
                logger.record(.init(
                    component: .daemon,
                    event: .inventoryCollectionFailed,
                    cause: cause
                ))
            }
            throw error
        }
    }
}

package enum HomebrewRemoteOperationTerminalLogDisposition {
    package static func failure(
        request: Data,
        receipt: Data
    ) -> BrewMDMEndpointLogDisposition {
        guard let request = try? decodeOperationFailureRequestV1(request),
              let receipt = try? decodeOperationFailureReceiptV1(receipt),
              receipt.operationId == request.operationId,
              receipt.deliveryAttemptId == request.deliveryAttemptId,
              receipt.offerDigest == request.offerDigest,
              receipt.journalDigest == request.journalDigest,
              receipt.stage == request.stage,
              receipt.failureReason == request.failureReason
        else {
            return .failed
        }
        return switch receipt.stage {
        case "prelaunch": .prelaunchFailed
        case "post-start": .postStartFailed
        default: .failed
        }
    }
}

package actor HomebrewInventoryPublicationPublisher {
    package typealias Reporter = @Sendable (Data?) async throws -> Data?
    package typealias SecondaryReporter = @Sendable () async throws -> Void

    private let report: Reporter
    private let dependencyEdgesReport: SecondaryReporter
    private let customAttributeReport: SecondaryReporter
    private let statusStore: BrewMDMDaemonStatusStore
    private let logger: any BrewMDMEndpointLogging
    private let now: @Sendable () -> UInt64
    private var active: PublicationRequest?
    private var pending: PublicationRequest?
    private var lastSuccessfulSignature: Data?
    private enum Artifact { case edges, attributes }
    private var unfinished: Set<Artifact> = []
    private var retry = ScanRetry()

    // Count periodic ticks, independent of wall-clock corrections. Recheck once
    // on the next scan in case collection raced an install, then every 2, 4
    // and at most 8 scans. Never treat a divergent scan as an acknowledgement.
    private struct ScanRetry {
        var observed: Data?
        var reported: Data?
        var interval = 1
        var skips = 0

        mutating func schedule(observed: Data, reported: Data) {
            interval = self.observed == observed && self.reported == reported ? min(8, interval * 2) : 1
            self.observed = observed
            self.reported = reported
            skips = interval - 1
        }
    }

    private struct PublicationRequest: Sendable {
        let signature: Data?
    }

    package init(
        report: @escaping Reporter,
        dependencyEdgesReport: @escaping SecondaryReporter = {},
        customAttributeReport: @escaping SecondaryReporter = {},
        statusStore: BrewMDMDaemonStatusStore,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger(),
        now: @escaping @Sendable () -> UInt64
    ) {
        self.report = report
        self.dependencyEdgesReport = dependencyEdgesReport
        self.customAttributeReport = customAttributeReport
        self.statusStore = statusStore
        self.logger = logger
        self.now = now
    }

    var isPublishing: Bool { active != nil }

    package func publishPeriodic(signature: Data) {
        if !isPublishing, retry.observed == signature, retry.skips > 0 {
            retry.skips -= 1
            return
        }
        publish(signature: signature)
    }

    // Enqueueing is deliberately non-blocking: result receipt handling must not wait for
    // collection or its bounded reporting retries.
    package func publish(signature: Data? = nil) {
        let request = PublicationRequest(signature: signature)
        if let signature {
            if signature == active?.signature {
                pending = request
                return
            }
            if !isPublishing, signature == lastSuccessfulSignature, unfinished.isEmpty {
                retry = ScanRetry()
                return
            }
            if signature == pending?.signature { return }
        }
        guard active == nil else {
            pending = request
            return
        }
        active = request
        Task { await drain() }
    }

    private func drain() async {
        while true {
            guard let request = active else { return }
            if let signature = request.signature, signature == lastSuccessfulSignature {
                if !unfinished.isEmpty { await publishSecondaryArtifacts() }
            } else {
                await publishSnapshot(request)
            }
            if let observed = request.signature, let reported = lastSuccessfulSignature,
               observed != reported || !unfinished.isEmpty {
                retry.schedule(observed: observed, reported: reported)
            } else {
                retry = ScanRetry()
            }
            if let reported = lastSuccessfulSignature, reported == pending?.signature {
                pending = nil
            }
            guard let next = pending else {
                active = nil
                return
            }
            pending = nil
            active = next
        }
    }

    private func publishSnapshot(_ request: PublicationRequest) async {
        // A lost reply may hide a new commit. Nothing from the previous
        // snapshot, including its dependency list, can be retried after this.
        lastSuccessfulSignature = nil
        unfinished = []
        logger.record(.init(component: .daemon, event: .inventoryCollectionTriggered))
        do {
            let reportedSignature = try await report(request.signature)
            try recordPublicationSuccess()
            logger.record(.init(component: .daemon, event: .inventoryPublished))
            if request.signature != nil { lastSuccessfulSignature = reportedSignature }
            unfinished = [.edges, .attributes]
            await publishSecondaryArtifacts()
        } catch {
            logger.record(.init(
                component: .daemon,
                event: .inventoryPublicationFailed,
                cause: Self.logCause(error)
            ))
            if let snapshot = try? BrewMDMDaemonStatusSnapshot.notConverging(
                reason: .inventoryPublicationUnavailable
            ) {
                statusStore.update(snapshot)
            }
        }
    }

    private func recordPublicationSuccess() throws {
        if statusStore.daemonStatus().blockingReason == .inventoryPublicationUnavailable {
            statusStore.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        }
        try statusStore.recordCheckIn(at: now())
    }

    private func publishSecondaryArtifacts() async {
        if unfinished.contains(.edges) {
            do {
                try await dependencyEdgesReport()
                unfinished.remove(.edges)
            } catch {
                logger.record(.init(
                    component: .daemon,
                    event: .dependencyEdgesPublicationFailed,
                    cause: Self.dependencyEdgesLogCause(error)
                ))
            }
        }
        if unfinished.contains(.attributes) {
            do {
                try await customAttributeReport()
                unfinished.remove(.attributes)
            } catch {
                logger.record(.init(
                    component: .daemon,
                    event: .customAttributePublicationFailed,
                    cause: Self.customAttributeLogCause(error)
                ))
            }
        }
    }

    private static func dependencyEdgesLogCause(
        _ error: any Error
    ) -> BrewMDMEndpointLogCause {
        switch error as? HomebrewDependencyEdgesReportError {
        case .invalidReport: .invalidDependencyReport
        case .tooManyPackages: .dependencyPackageLimitExceeded
        case .commandFailed: .dependencyCommandFailed
        case .invalidDependencyOutput: .invalidDependencyOutput
        case .collectionFailed: .dependencyCollectionFailed
        case .unavailable: .inventoryUnavailable
        case .terminal: .inventoryTerminal
        case .cancelled: .inventoryCancelled
        case nil: .unclassified
        }
    }

    private static func customAttributeLogCause(
        _ error: any Error
    ) -> BrewMDMEndpointLogCause {
        switch error as? AgentHTTPTransportError {
        case .invalidRequest: .invalidRequest
        case .invalidOrigin: .invalidOrigin
        case .transportFailed: .transportFailure
        case .cancelled: .cancelled
        case .requestTooLarge: .requestTooLarge
        case .responseTooLarge: .responseTooLarge
        case .invalidResponse: .invalidResponse
        case nil: .unclassified
        }
    }

    private static func logCause(_ error: any Error) -> BrewMDMEndpointLogCause {
        switch error as? HomebrewInventoryReportError {
        case .invalidReport: .inventoryInvalidReport
        case .requestTooLarge: .inventoryRequestTooLarge
        case .terminal: .inventoryTerminal
        case .unavailable: .inventoryUnavailable
        case .cancelled: .inventoryCancelled
        case nil:
            homebrewInventoryCollectorLogCause(error) ?? .inventoryUnavailable
        }
    }
}

package struct HomebrewInventoryPublicationTrigger: Sendable {
    private let monitor: HomebrewInventoryChangeMonitor

    package init(publisher: HomebrewInventoryPublicationPublisher) {
        monitor = HomebrewInventoryChangeMonitor(
            scan: { throw HomebrewInventoryStableStateScannerError.unavailable },
            publisher: publisher
        )
    }

    package init(monitor: HomebrewInventoryChangeMonitor) {
        self.monitor = monitor
    }

    package func resultAccepted(request: Data, receipt: Data) async {
        guard let result = try? decodeOperationResultV1(request),
              let response = try? decodeOperationResultReceiptV1(receipt),
              let outputManifestDigest = try? digestText(.outputManifest(result.outputManifest)),
              response.operationId == result.operationId,
              response.deliveryAttemptId == result.deliveryAttemptId,
              response.offerDigest == result.offerDigest,
              response.containmentReportDigest == result.containmentReportDigest,
              response.outputManifestDigest == outputManifestDigest,
              response.targetState == "succeeded"
        else {
            return
        }
        await monitor.publishAfterManagedResult()
    }

    private func digestText(_ message: OperationMessageV1) throws -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(try hashOperationV1(message))
    }
}

package struct HomebrewRemoteOperationComposition: Sendable {
    private let worker: HomebrewRemoteOperationWorker
    private let recoveryLogger: any BrewMDMEndpointLogging

    package init(
        agentVersion: String,
        custodian: BrewMDMEnrollmentCustodian,
        bindingStore: any BrewMDMEnrollmentBindingStoring,
        keyProvider: any DeviceIdentityKeyProvider,
        policyStore: DarwinAtomicPolicyTrustStore,
        inventoryCollector: HomebrewInventoryCollector,
        statusStore: BrewMDMDaemonStatusStore,
        inventoryChangeMonitor: HomebrewInventoryChangeMonitor,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger()
    ) {
        self.recoveryLogger = logger
        let authenticatedTransport = HomebrewRemoteAuthenticatedTransport(
            custodian: custodian,
            statusStore: statusStore,
            inventoryPublicationTrigger: HomebrewInventoryPublicationTrigger(
                monitor: inventoryChangeMonitor
            ),
            logger: logger,
            now: Self.unixSeconds
        )
        let client = HomebrewRemoteOperationClient(
            ports: authenticatedTransport.operationPorts(),
            now: Self.unixSeconds
        )
        let reportGivenUp: @Sendable () -> Void = { logger.record(.init(component: .daemon, event: .operationReportGivenUp)) }
        let journal = DarwinHomebrewRemoteOperationJournal(reportGivenUp: reportGivenUp)
        let committer = HomebrewRemoteOperationJournalCommitter(
            journal: journal,
            client: client,
            now: Self.unixSeconds
        )
        let policyProvider = HomebrewRemotePolicyProvider(
            store: policyStore,
            bindingStore: bindingStore,
            keyProvider: keyProvider
        )
        let targetBindingProvider = HomebrewRemoteTargetBindingProvider(
            bindingStore: bindingStore,
            keyProvider: keyProvider
        )
        let reportLatch = DarwinHomebrewContainmentReportLatch()
        let invocationGate = DarwinHomebrewContainmentInvocationGate()
        let greedyOutdatedRunner = MacOSHomebrewProcessRunner()
        let stateCollector = HomebrewInventoryAuthoritativeStateCollector(collectContents: {
            let policy = try await policyProvider.enforcementContext()
            let content = try await inventoryCollector.collect(
                agentVersion: agentVersion,
                catalogueFormulaIdentities: policy.catalogueFormulaIdentities
            ).content
            let greedyOutput = try await greedyOutdatedRunner.collectGreedyOutdated()
            let greedyOutdated = try HomebrewInventoryCollector.decodeGreedyOutdated(
                greedyOutput,
                installed: content.installed
            )
            return (content, greedyOutdated)
        })
        // Formula operations are admitted against the device's customer mirror
        // assignment before they start (macos-agent #284).
        let mirrorAdmission = Self.makeMirrorAdmission(
            transport: authenticatedTransport,
            policyProvider: policyProvider
        )
        let upgradeSafetyCoordinator = UpgradeSafetyDeferralCoordinator(
            detector: DarwinUpgradeSafetyBlockingProcessDetector(),
            store: DarwinUpgradeSafetyDeferralStore(),
            reporter: authenticatedTransport,
            now: Self.unixSeconds
        )
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: policyProvider,
            predictor: MacOSHomebrewDependencyPlanPredictor(),
            stateCollector: stateCollector,
            executor: MacOSHomebrewFixedOperationExecutor(),
            tapExecutor: TapOperationExecutor(launcher: MacOSTapOperationLauncher()),
            reportSink: HomebrewContainmentReportSink { report in
                try await authenticatedTransport.submitContainmentReport(report)
            },
            endpointSecrets: authenticatedTransport,
            licenceEvidenceCollector: HomebrewInstallCandidateLicenceEvidenceCollector(
                metadataRunner: MacOSHomebrewProcessRunner(),
                dependencyRunner: MacOSHomebrewProcessRunner(),
                now: { Date() }
            ),
            licenceEvidenceReporter: authenticatedTransport,
            reportLatch: reportLatch,
            mirrorAdmission: mirrorAdmission,
            upgradeSafetyGate: upgradeSafetyCoordinator
        )
        let policyRefresher = HomebrewRemotePolicyRefresher(
            custodian: custodian,
            bindingStore: bindingStore,
            store: policyStore,
            keyProvider: keyProvider,
            statusStore: statusStore
        )
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: invocationGate,
            reportLatch: reportLatch,
            targetBindingProvider: targetBindingProvider,
            policyRefresher: policyRefresher,
            policyIdentityProvider: policyProvider,
            runner: coordinator,
            committer: committer,
            upgradeSafetyGate: upgradeSafetyCoordinator,
            upgradeSafetyPolicyProvider: policyProvider
        )
        worker = Self.makeWorker(
            client: client,
            committer: committer,
            runner: adapter,
            command: Self.makeCommandAssembly(
                client: client, custodian: custodian, reportGivenUp: reportGivenUp
            ),
            policyConvergenceRefresher: HomebrewRemotePolicyConvergenceRefresher(
                refreshOnline: policyRefresher.refreshOnline,
                policyProvider: policyProvider,
                scripts: ScriptPolicyConvergence(
                    custodian: custodian, bindingStore: bindingStore, keyProvider: keyProvider,
                    gate: invocationGate, coordinator: coordinator, now: Self.unixSeconds
                ),
                upgradeSafetyDrainer: upgradeSafetyCoordinator,
                logger: logger,
                tapTrust: Self.makeTapTrustConvergence(
                    custodian: custodian, policyProvider: policyProvider, gate: invocationGate
                ),
                scriptWork: { await Self.exchangeScriptWork(custodian: custodian) }
            ),
            upgradeSafetyDrainer: upgradeSafetyCoordinator,
            reportWaiting: Self.reportWaiting(statusStore: statusStore, logger: logger)
        )
    }

    /// The policy's scripts run as before only when there is no runner, or no work route and
    /// the runner is done with the work it had.
    private static func exchangeScriptWork(custodian: BrewMDMEnrollmentCustodian) async -> Bool {
        if ScriptWorkCourier.runnerIsAbsent() { return true }
        guard let context = try? await custodian.verifiedReportingContext(),
              let transport = try? URLSessionAgentHTTPTransport(baseOrigin: context.origin)
        else { return false }
        return await ScriptWorkCourier(
            sessionAcquirer: custodian, transport: transport,
            enrollment: "\(context.binding.instanceID)/\(context.binding.deviceID)"
        ).exchange()
    }

    private static func makeTapTrustConvergence(
        custodian: BrewMDMEnrollmentCustodian, policyProvider: HomebrewRemotePolicyProvider,
        gate: any HomebrewContainmentInvocationGating
    ) -> ManagedTapTrustConvergence {
        let reconciler = ManagedTapTrustReconciler(gate: gate)
        return ManagedTapTrustConvergence(
            accepted: { try await policyProvider.acceptedPolicy() },
            reconcile: { await reconciler.reconcile($0) },
            deliver: { report in
                let transport = try URLSessionAgentHTTPTransport(baseOrigin: await custodian.reportingOrigin())
                await TapTrustReporter(sessionAcquirer: custodian, transport: transport).deliver(report)
            },
            discard: { TapTrustReporter.discard() },
            now: Self.unixSeconds
        )
    }

    private static func makeCommandAssembly(
        client: HomebrewRemoteOperationClient,
        custodian: BrewMDMEnrollmentCustodian,
        reportGivenUp: @escaping @Sendable () -> Void
    ) -> HomebrewRemoteCommandAssembly {
        let commandWorker = HomebrewReadOnlyCommandWorker(
            journal: DarwinHomebrewReadOnlyCommandJournal(reportGivenUp: reportGivenUp),
            client: client,
            now: Self.unixSeconds
        )
        let commandTelemetryRecorder = BrewCommandTelemetryRecorder(
            directory: URL(fileURLWithPath: "/private/var/db/brewmdm", isDirectory: true)
        )
        let commandTelemetryReporter: @Sendable (CommandOfferV1) async -> Void = { offer in
            // Preserve only the argument shape. The recorder deliberately
            // retains neither flag text nor a package target.
            commandTelemetryRecorder.record(
                command: offer.subcommand,
                arguments: offer.flags.map { _ in "-" }
                    + (offer.target == nil ? [] : ["target"])
            )
            guard let origin = try? await custodian.reportingOrigin(),
                  let transport = try? URLSessionAgentHTTPTransport(baseOrigin: origin)
            else { return }
            await BrewCommandTelemetryReportClient(
                recorder: commandTelemetryRecorder,
                sessionAcquirer: custodian,
                transport: transport
            ).reportBestEffort()
        }
        return HomebrewRemoteCommandAssembly(
            worker: commandWorker,
            telemetryReporter: commandTelemetryReporter
        )
    }

    // The production worker carries no tap execution path: tap execution is not
    // part of v1, so a tap offer reaches the worker's refusal and nothing runs.
    // The tap types stay for a later programme; `makeTapWorker` below remains
    // their assembly point but is deliberately not wired here. Tests share this
    // assembly point so they exercise the shipped worker, not a stand-in.
    // Every collaborator stays explicit at this boundary so a test cannot omit one.
    package static func makeWorker(
        client: HomebrewRemoteOperationClient,
        committer: HomebrewRemoteOperationJournalCommitter,
        runner: any HomebrewRemoteOperationWorkerRunning,
        command: HomebrewRemoteCommandAssembly,
        policyConvergenceRefresher: any HomebrewRemotePolicyConvergenceRefreshing,
        upgradeSafetyDrainer: any HomebrewRemoteUpgradeSafetyDraining = NoUpgradeSafetyDrainer(),
        reportWaiting: @escaping @Sendable (Bool) -> Void = { _ in }
    ) -> HomebrewRemoteOperationWorker {
        HomebrewRemoteOperationWorker(
            client: client,
            committer: committer,
            runner: runner,
            commandWorker: command.worker,
            commandTelemetryReporter: command.telemetryReporter,
            policyConvergenceRefresher: policyConvergenceRefresher,
            upgradeSafetyDrainer: upgradeSafetyDrainer,
            reportWaiting: reportWaiting
        )
    }

    // Production and fidelity tests share this assembly point so a test cannot
    // silently replace the durable journal or containment adapter with a more
    // permissive double.
    package static func makeTapWorker(
        journalStore: any TapOperationJournalPersisting,
        client: HomebrewRemoteOperationClient,
        targetBindingProvider: any HomebrewContainmentRemoteTargetBindingProviding,
        coordinator: HomebrewContainmentCoordinator,
        now: @escaping @Sendable () -> UInt64,
        recorder: any TapAttemptEventRecording
    ) -> TapOperationJournalWorker {
        TapOperationJournalWorker(
            journal: TapOperationJournal(store: journalStore, recorder: recorder),
            client: client,
            containment: TapOperationContainmentAdapter(
                targetBindingProvider: targetBindingProvider,
                coordinator: coordinator,
                recorder: recorder
            ),
            now: now,
            recorder: recorder
        )
    }

    package func run() async {
        while !Task.isCancelled {
            switch await worker.runCycle() {
            case .cancelled:
                return
            case .immediateRepoll, .operationProcessed:
                continue
            case .recoveryRetry(let afterSeconds):
                do {
                    try await Task.sleep(for: .seconds(Int64(afterSeconds)))
                } catch {
                    return
                }
            case .unsupportedRecoveryVersion:
                recoveryLogger.record(.init(
                    component: .daemon,
                    event: .operationRecoveryRefused,
                    cause: .unsupportedRecoveryVersion
                ))
                // An incompatible in-flight journal is retained for operator
                // recovery. Do not poll ahead or reinterpret it as terminal.
                return
            }
        }
    }

    private static func makeMirrorAdmission(
        transport: HomebrewRemoteAuthenticatedTransport,
        policyProvider: HomebrewRemotePolicyProvider
    ) -> HomebrewMirrorAdmissionGate {
        HomebrewMirrorAdmissionGate(
            transport: transport,
            store: DarwinHomebrewMirrorAssignmentStore(),
            formulaMetadata: MacOSHomebrewMirrorFormulaMetadataReader(),
            identity: {
                let publicKey = try await policyProvider.devicePublicKey()
                let binding = try policyProvider.checkedBinding(verifyingWith: publicKey)
                return HomebrewMirrorEndpointIdentity(
                    instanceID: binding.instanceID,
                    deviceID: binding.deviceID
                )
            },
            trustReader: {
                let publicKey = try await policyProvider.devicePublicKey()
                return {
                    let binding = try policyProvider.checkedBinding(verifyingWith: publicKey)
                    return try PolicyTrustManager(store: policyProvider.store).currentPinnedTrust(
                        authority: binding.policyBootstrapAuthority()
                    )
                }
            }
        )
    }

    private static func unixSeconds() -> UInt64 {
        let seconds = Date().timeIntervalSince1970
        return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
    }
}

package enum HomebrewOperationOfferTransport: Equatable, Sendable {
    case webSocket
    case longPoll
}

package struct HomebrewOperationOfferReception: Equatable, Sendable {
    package let bytes: Data?
    package let transport: HomebrewOperationOfferTransport

    package init(bytes: Data?, transport: HomebrewOperationOfferTransport) {
        self.bytes = bytes
        self.transport = transport
    }
}

package struct HomebrewOperationOfferReceiver: Sendable {
    package typealias WebSocketOffer = @Sendable (DeviceSessionCredential) async throws -> Data
    package typealias LongPollOffer = @Sendable (DeviceSessionCredential) async throws -> Data?

    private let webSocketOffer: WebSocketOffer
    private let longPollOffer: LongPollOffer

    package init(
        webSocketOffer: @escaping WebSocketOffer,
        longPollOffer: @escaping LongPollOffer
    ) {
        self.webSocketOffer = webSocketOffer
        self.longPollOffer = longPollOffer
    }

    package func receive(
        credential: DeviceSessionCredential
    ) async throws -> HomebrewOperationOfferReception {
        do {
            return HomebrewOperationOfferReception(
                bytes: try await webSocketOffer(credential),
                transport: .webSocket
            )
        } catch AgentHTTPTransportError.transportFailed {
            return HomebrewOperationOfferReception(
                bytes: try await longPollOffer(credential),
                transport: .longPoll
            )
        }
    }
}

package struct BrewMDMAuthenticatedDeviceRequest: Sendable {
    package typealias Request<Result: Sendable> =
        @Sendable (DeviceSessionCredential) async throws -> Result

    private let sessionAcquirer: any DeviceSessionAcquiring

    package init(sessionAcquirer: any DeviceSessionAcquiring) {
        self.sessionAcquirer = sessionAcquirer
    }

    package func perform<Result: Sendable>(
        _ request: Request<Result>
    ) async throws -> Result {
        let credential = try await sessionAcquirer.acquireSession()
        do {
            return try await request(credential)
        } catch {
            guard Self.isUnauthorized(error) else { throw error }
            await sessionAcquirer.invalidateSession(rejectedCredential: credential)
            let replacement = try await sessionAcquirer.acquireSession()
            do {
                return try await request(replacement)
            } catch {
                guard Self.isUnauthorized(error) else { throw error }
                await sessionAcquirer.invalidateSession(
                    rejectedCredential: replacement
                )
                throw error
            }
        }
    }

    private static func isUnauthorized(_ error: any Error) -> Bool {
        if case AgentOperationAuthenticationError.unauthorized = error {
            return true
        }
        if case EndpointUpdateAuthenticationError.unauthorized = error {
            return true
        }
        return false
    }
}

package struct HomebrewRemoteAuthenticatedTransport: Sendable {
    let custodian: BrewMDMEnrollmentCustodian
    let statusStore: BrewMDMDaemonStatusStore
    let inventoryPublicationTrigger: HomebrewInventoryPublicationTrigger
    let logger: any BrewMDMEndpointLogging
    let now: @Sendable () -> UInt64

    func operationPorts() -> HomebrewRemoteOperationHTTPPorts {
        HomebrewRemoteOperationHTTPPorts(
            receiveCommandOffer: { try await receiveCommandOffer() },
            receiveOffer: { try await receiveOffer() },
            acknowledge: { try await operationRequest($0, kind: .acknowledge) },
            start: { try await operationRequest($0, kind: .start) },
            outputChunk: { try await operationRequest($0, kind: .outputChunk) },
            commandOutputChunk: { try await operationRequest($0, kind: .commandOutputChunk) },
            result: { try await operationRequest($0, kind: .result) },
            commandResult: { try await operationRequest($0, kind: .commandResult) },
            failure: { try await operationRequest($0, kind: .failure) },
            commandFailure: { try await operationRequest($0, kind: .commandFailure) },
            confirmSession: { try await confirmSession() }
        )
    }

    func submitContainmentReport(_ report: HomebrewContainmentReportV1) async throws {
        let body = try encodeHomebrewContainmentReportTransportV1(report)
        let response = try await authenticatedRequest { transport, credential in
            let response = try await transport.containment(
                body: body,
                credential: credential
            )
            if response.statusCode == 401 {
                throw AgentOperationAuthenticationError.unauthorized
            }
            return response
        }
        guard response.statusCode == 200 else {
            throw HomebrewRemoteOperationCompositionError.unavailable
        }
        let receipt = try validateHomebrewContainmentReportReceiptV1(
            response.body,
            executionID: report.executionId
        )
        try statusStore.recordCheckIn(at: receipt.acceptedAt)
        try statusStore.recordCompliance(
            receipt.compliance == .compliant ? .compliant : .nonCompliant,
            outcome: receipt.outcome
        )
    }

    private enum OperationRequestKind {
        case acknowledge
        case start
        case outputChunk
        case commandOutputChunk
        case result
        case commandResult
        case failure
        case commandFailure
    }

    private func receiveOffer() async throws -> Data? {
        let reception = try await authenticatedRequest { transport, credential in
            try await HomebrewOperationOfferReceiver(
                webSocketOffer: { try await transport.webSocketOperationOffer(credential: $0) },
                longPollOffer: { try await transport.longPollOperationOffer(credential: $0) }
            ).receive(credential: credential)
        }
        try statusStore.recordCheckIn(at: now())
        if reception.transport == .longPoll {
            logger.record(.init(component: .daemon, event: .operationOfferLongPollFallback))
        }
        if reception.bytes != nil {
            logger.record(.init(
                component: .daemon,
                event: reception.transport == .webSocket
                    ? .operationOfferWebSocketReceived : .operationOfferLongPollReceived
            ))
        }
        return reception.bytes
    }

    private func receiveCommandOffer() async throws -> Data? {
        let offer = try await authenticatedRequest { transport, credential in
            try await transport.commandOffer(credential: credential)
        }
        try statusStore.recordCheckIn(at: now())
        return offer
    }

    private func operationRequest(
        _ body: Data,
        kind: OperationRequestKind
    ) async throws -> Data {
        let receipt: Data
        do {
            receipt = try await authenticatedRequest { transport, credential in
                switch kind {
                case .acknowledge:
                    try await transport.acknowledgeOperation(
                        body: body,
                        credential: credential
                    )
                case .start:
                    try await transport.startOperation(body: body, credential: credential)
                case .outputChunk:
                    try await transport.sendOperationOutputChunk(
                        body: body,
                        credential: credential
                    )
                case .commandOutputChunk:
                    try await transport.sendCommandOutputChunk(body: body, credential: credential)
                case .result:
                    try await transport.sendOperationResult(body: body, credential: credential)
                case .commandResult:
                    try await transport.sendCommandResult(body: body, credential: credential)
                case .failure:
                    try await transport.sendOperationFailure(
                        body: body,
                        credential: credential
                    )
                case .commandFailure:
                    try await transport.sendCommandFailure(body: body, credential: credential)
                }
            }
        } catch {
            let isCommand = switch kind {
            case .commandOutputChunk, .commandResult, .commandFailure: true
            default: false
            }
            throw Self.reportError(error, isCommand: isCommand)
        }
        if case .result = kind {
            await inventoryPublicationTrigger.resultAccepted(request: body, receipt: receipt)
        }
        switch kind {
        case .start:
            logger.record(.init(component: .daemon, event: .operationStarted))
        case .result, .commandResult:
            let disposition: BrewMDMEndpointLogDisposition
            if (try? decodeOperationResultReceiptV1(receipt).targetState) == "succeeded"
              || (try? decodeCommandResultReceiptV1(receipt).targetState) == "succeeded"
            {
                disposition = .succeeded
            } else {
                disposition = .failed
            }
            logger.record(.init(
                component: .daemon,
                event: .operationTerminal,
                disposition: disposition
            ))
        case .failure, .commandFailure:
            logger.record(.init(
                component: .daemon,
                event: .operationTerminal,
                disposition: HomebrewRemoteOperationTerminalLogDisposition.failure(
                    request: body,
                    receipt: receipt
                )
            ))
        case .acknowledge, .outputChunk, .commandOutputChunk:
            break
        }
        try statusStore.recordCheckIn(at: now())
        return receipt
    }

    func authenticatedRequest<Result: Sendable>(
        _ request: @escaping @Sendable (
            URLSessionAgentHTTPTransport,
            DeviceSessionCredential
        ) async throws -> Result
    ) async throws -> Result {
        let origin = try await custodian.reportingOrigin()
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
        return try await BrewMDMAuthenticatedDeviceRequest(
            sessionAcquirer: custodian
        ).perform { credential in
            try await request(transport, credential)
        }
    }
}

extension HomebrewRemoteAuthenticatedTransport: HomebrewEndpointSecretProviding {
    package func stage(
        for operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewEndpointSecretContext {
        let operationID = operation.operationID.uuidString.lowercased()
        let deliveryAttemptID = operation.deliveryAttemptID.uuidString.lowercased()
        let offerDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            operation.canonicalOfferDigest
        )
        let deliveryBytes = try await authenticatedRequest { transport, credential in
            try await transport.endpointSecretDelivery(
                operationID: operationID,
                deliveryAttemptID: deliveryAttemptID,
                offerDigest: offerDigest,
                credential: credential
            )
        }
        guard let deliveryBytes else { return .empty }
        let delivery = try EndpointSecretProtocolV1.decodeDelivery(deliveryBytes)
        guard delivery.operationId == operationID,
              delivery.deliveryAttemptId == deliveryAttemptID,
              delivery.offerDigest == offerDigest
        else { throw HomebrewRemoteOperationCompositionError.unavailable }
        let context = try HomebrewEndpointSecretContext(
            delivery: delivery,
            acceptedAt: now()
        )
        guard let receipt = context.receipt else {
            throw HomebrewRemoteOperationCompositionError.unavailable
        }
        let receiptBytes = try JSONEncoder().encode(receipt)
        let response = try await authenticatedRequest { transport, credential in
            try await transport.endpointSecretReceipt(receiptBytes, credential: credential)
        }
        guard try EndpointSecretProtocolV1.decodeReceipt(response) == receipt else {
            throw HomebrewRemoteOperationCompositionError.unavailable
        }
        return context
    }
}

extension HomebrewRemoteAuthenticatedTransport: HomebrewMirrorAdmissionTransporting {
    package func fetchMirrorAssignment() async throws -> HomebrewMirrorAssignmentFetch {
        let bytes = try await authenticatedRequest { transport, credential in
            try await transport.mirrorAssignment(credential: credential)
        }
        return bytes.map { .assignment($0) } ?? .none
    }

    package func sendMirrorAssignmentReceipt(_ body: Data) async throws {
        try await authenticatedRequest { transport, credential in
            try await transport.mirrorAssignmentEvent(body, receipt: true, credential: credential)
        }
    }

    package func sendMirrorEffectiveReport(_ body: Data) async throws {
        try await authenticatedRequest { transport, credential in
            try await transport.mirrorAssignmentEvent(body, receipt: false, credential: credential)
        }
    }

    package func requestMirrorArtefactOffer(_ body: Data) async throws -> HomebrewMirrorOfferAnswer {
        let offer = try await authenticatedRequest { transport, credential in
            try await transport.mirrorArtefactOffer(body, credential: credential)
        }
        return offer.map { .offer($0) } ?? .refused
    }

    package func requestMirrorArtefactAdmission(_ body: Data) async throws -> HomebrewMirrorAdmissionAnswer {
        let grant = try await authenticatedRequest { transport, credential in
            try await transport.mirrorArtefactAdmission(body, credential: credential)
        }
        return grant.map { .grant($0) } ?? .refused
    }
}

extension HomebrewRemoteAuthenticatedTransport:
    HomebrewCandidateLicenceEvidenceReporting
{
    package func submit(
        _ evidence: InstallCandidateLicenceEvidenceV1
    ) async throws {
        let bytes = try JSONEncoder().encode(evidence)
        try await authenticatedRequest { transport, credential in
            try await transport.reportInstallCandidateLicenceEvidence(
                bytes,
                credential: credential
            )
        }
    }
}

extension HomebrewRemoteAuthenticatedTransport: UpgradeSafetyStatusReporting {
    package func reportUpgradeSafetyStatus(
        _ body: Data
    ) async throws -> UpgradeSafetyStatusDeliveryOutcome {
        let result = try await confirmedRequest { transport, credential in
            try await transport.reportUpgradeSafetyStatus(body, credential: credential)
        }
        switch result {
        case .accepted(let receipt, let replayed):
            try statusStore.recordCheckIn(at: receipt.acceptedAt)
            return .accepted(receipt, replayed: replayed)
        case .conflict:
            return .conflict
        case .expired:
            return .expired
        }
    }
}

private func homebrewInventoryCollectorLogCause(
    _ error: any Error
) -> BrewMDMEndpointLogCause? {
    switch error as? HomebrewInventoryCollectorError {
    case .invalidCatalogueFormulaIdentities: .invalidCatalogueFormulaIdentities
    case .inventoryCommandFailed: .inventoryCommandFailed
    case .formulaMetadataCommandFailed: .formulaMetadataCommandFailed
    case .outdatedCommandFailed: .outdatedCommandFailed
    case .versionCommandFailed: .versionCommandFailed
    case .invalidInventorySource: .invalidInventorySource
    case .invalidInventoryProjection(let error):
        .invalidInventorySourceDiagnostic(
            "protocol-\(error.code.rawValue)"
                + (error.path.isEmpty ? "" : "-at-\(error.path.joined(separator: "-"))")
        )
    case .invalidVersionOutput: .invalidVersionOutput
    case .invalidSnapshot: .invalidSnapshot
    case nil: nil
    }
}

package struct HomebrewRemoteTargetBindingProvider:
    HomebrewContainmentRemoteTargetBindingProviding, Sendable
{
    private let bindingStore: any BrewMDMEnrollmentBindingStoring
    private let keyProvider: any DeviceIdentityKeyProvider

    package init(
        bindingStore: any BrewMDMEnrollmentBindingStoring,
        keyProvider: any DeviceIdentityKeyProvider
    ) {
        self.bindingStore = bindingStore
        self.keyProvider = keyProvider
    }

    package func currentTargetBinding() async throws
        -> HomebrewContainmentRemoteTargetBinding
    {
        let signingKey = try await keyProvider.loadOrCreateSigningKey()
        let publicKey = try await signingKey.publicKeyX963()
        let binding = try bindingStore.read(verifyingWith: publicKey)
        guard publicKey.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              publicKey.first == 0x04,
              (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil
        else {
            throw HomebrewRemoteOperationCompositionError.unavailable
        }
        let fingerprint = Data(SHA256.hash(data: publicKey))
        guard fingerprint == binding.keyFingerprint else {
            throw HomebrewRemoteOperationCompositionError.unavailable
        }
        return HomebrewContainmentRemoteTargetBinding(
            endpointID: binding.deviceID,
            deviceKeyID: binding.keyID,
            deviceKeyFingerprint: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                fingerprint
            ),
            authorityVersion: binding.deviceAuthorityVersion
        )
    }
}

private struct HomebrewRemotePolicyProvider:
    HomebrewContainmentRemotePolicyIdentityProviding,
    ScriptAdmissionProviding,
    Sendable
{
    let store: DarwinAtomicPolicyTrustStore
    let bindingStore: any BrewMDMEnrollmentBindingStoring
    let keyProvider: any DeviceIdentityKeyProvider

    func currentPolicyIdentity() async throws -> HomebrewContainmentRemotePolicyIdentity {
        let context = try await enforcementContext()
        return HomebrewContainmentRemotePolicyIdentity(
            effectiveRevision: context.effectiveRevision,
            authenticatedEnvelopeDigest: context.authenticatedEnvelopeDigest
        )
    }

    func enforcementContext() async throws -> PolicyEnforcementContext {
        let publicKey = try await devicePublicKey()
        let binding = try checkedBinding(verifyingWith: publicKey)
        return try await PolicyTrustManager(store: store).enforcementContext(
            authority: try binding.policyBootstrapAuthority()
        )
    }

    func acceptedPolicy() async throws -> ManagedTapTrustConvergence.Accepted {
        let binding = try checkedBinding(verifyingWith: try await devicePublicKey())
        return .init(
            enrolment: D8EnrolmentBinding(binding),
            policy: try await PolicyTrustManager(store: store).acceptedPolicy(
                authority: try binding.policyBootstrapAuthority()
            )
        )
    }

    func withAcceptedHead<Result: Sendable>(
        _ decide: @Sendable (PolicyEnforcementContext) throws -> Result
    ) async throws -> Result {
        let key = try await devicePublicKey()
        let binding = try checkedBinding(verifyingWith: key)
        return try await PolicyTrustManager(store: store).withEnforcementContext(
            authority: try binding.policyBootstrapAuthority(), decide
        )
    }

    func devicePublicKey() async throws -> Data {
        let signingKey = try await keyProvider.loadOrCreateSigningKey()
        return try await signingKey.publicKeyX963()
    }

    func checkedBinding(verifyingWith publicKey: Data) throws -> BrewMDMEnrollmentBinding {
        let binding = try bindingStore.read(verifyingWith: publicKey)
        guard publicKey.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              publicKey.first == 0x04,
              (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil,
              Data(SHA256.hash(data: publicKey)) == binding.keyFingerprint
        else {
            throw HomebrewRemoteOperationCompositionError.unavailable
        }
        return binding
    }
}
