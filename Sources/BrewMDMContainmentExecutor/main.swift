import BrewMDMDaemon
import BrewMDMDiagnostics
import BrewMDMDeviceIdentity
import BrewMDMEndpointLogStreaming
import BrewMDMInventoryCollector
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Darwin
import Foundation

private struct SystemInventoryClock: HomebrewInventoryClock {
    func now() async -> Date { Date() }
}

@main
enum BrewMDMContainmentExecutorMain {
    static func main() async {
        let logger = ContainmentEndpointLogBuffer(
            base: DarwinDiagnosticsLevelLogger(
                component: .containment,
                base: BrewMDMSystemEndpointLogger(),
                now: currentUnixSeconds
            ),
            recorder: nil,
            recorderFactory: {
                try EndpointLogStreamOutbox.makeRecorder(
                    location: BrewMDMEndpointLogStreamStore.location,
                    now: currentUnixSeconds,
                    unixNanoseconds: currentUnixNanoseconds
                )
            }
        )
        logger.record(BrewMDMEndpointLogRecord(
            component: .containment,
            event: .containmentStarted
        ))
        let presentation: ContainmentCommandPresentation
        do {
            presentation = try await execute(logger: logger)
        } catch HomebrewContainmentCoordinatorError.operationInProgress {
            logger.record(BrewMDMEndpointLogRecord(
                component: .containment,
                event: .containmentTerminal,
                cause: .concurrentRun,
                disposition: .failed
            ))
            await logger.flush()
            try? FileHandle.standardError.write(contentsOf: Data("containment-busy\n".utf8))
            exit(EX_TEMPFAIL)
        } catch {
            logger.record(BrewMDMEndpointLogRecord(
                component: .containment,
                event: .containmentTerminal,
                disposition: .failed
            ))
            await logger.flush()
            try? FileHandle.standardError.write(contentsOf: Data("containment-unavailable\n".utf8))
            exit(EX_UNAVAILABLE)
        }
        await logger.flush()
        do {
            try FileHandle.standardOutput.write(contentsOf: Data(presentation.standardOutput.utf8))
        } catch {
            exit(EX_IOERR)
        }
        exit(presentation.exitStatus)
    }

    private static func execute(
        logger: any BrewMDMEndpointLogging
    ) async throws -> ContainmentCommandPresentation {
        guard let agentVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String, !agentVersion.isEmpty else {
            throw ContainmentCompositionError.unavailable
        }
        let policyStore = DarwinAtomicPolicyTrustStore()
        let processRunner = MacOSHomebrewProcessRunner()
        let inventory = HomebrewInventoryCollector(
            runner: processRunner,
            clock: SystemInventoryClock()
        )
        // No policy assigned is an open default, never a refusal (macos-agent #665).
        let policySource = BrewMDMContainmentPolicyContextSource(
            cached: { try await currentPolicyContext(store: policyStore) },
            refresh: { try await refreshPolicy(store: policyStore) },
            openDefault: { try await openDefaultPolicyContext(store: policyStore) }
        )
        let scheduledPolicyProvider = FreshContainmentPolicyProvider(
            refresh: BrewMDMContainmentPolicyContextSource.refreshTolerating(
                noPolicyAssigned: { try await refreshPolicy(store: policyStore) },
                holdsPolicy: { (try? await currentPolicyContext(store: policyStore)) != nil }
            ),
            current: { try await policySource.enforcementContext() }
        )
        let commandArguments = Array(CommandLine.arguments.dropFirst())
        let stateCollector = HomebrewInventoryAuthoritativeStateCollector(collectContents: {
            let policy = try await policySource.enforcementContext()
            if commandArguments.isEmpty {
                return try await inventory.collectForContainment(catalogueFormulaIdentities: policy.catalogueFormulaIdentities) {
                    try await processRunner.collectGreedyOutdated()
                }
            }
            let content = try await inventory.collect(
                agentVersion: agentVersion,
                catalogueFormulaIdentities: policy.catalogueFormulaIdentities
            ).content
            let greedyOutput = try await processRunner.collectGreedyOutdated()
            let greedyOutdated = try HomebrewInventoryCollector.decodeGreedyOutdated(
                greedyOutput,
                installed: content.installed
            )
            return (content, greedyOutdated)
        })
        let reportSink = makeReportSink()
        // Scheduled and local runs have no operation the control plane could
        // admit, so a selected customer mirror refuses their formula installs
        // and upgrades (macos-agent #284). The guard reads stored state only.
        let mirrorGuard = HomebrewMirrorLocalGuard(store: DarwinHomebrewMirrorAssignmentStore())
        if commandArguments.isEmpty {
            let result = try await HomebrewContainmentScheduledInvocationRunner(
                policyProvider: scheduledPolicyProvider,
                predictor: MacOSHomebrewDependencyPlanPredictor(),
                stateCollector: stateCollector,
                executor: MacOSHomebrewFixedOperationExecutor(),
                reportSink: reportSink,
                reportLatch: DarwinHomebrewContainmentReportLatch(),
                mirrorAdmission: mirrorGuard
            ).run()
            let presentation = HomebrewContainmentScheduledPresentation(result: result)
            logger.record(BrewMDMEndpointLogRecord(
                component: .containment,
                event: .containmentTerminal,
                disposition: scheduledDisposition(for: result)
            ))
            return ContainmentCommandPresentation(
                standardOutput: presentation.standardOutput,
                exitStatus: presentation.exitStatus
            )
        }

        // A signed-in user's forwarded `brew update` and `brew upgrade` with no
        // operand (macos-agent #440). The daemon is the only caller; the fixed
        // argv is its closed request vocabulary, never the user's text.
        if commandArguments == ["update"] {
            let result = try await forwardedUpdate(policySource: policySource, stateCollector: stateCollector, processRunner: processRunner)
            return localPresentation(result, command: .update, logger: logger)
        }
        if commandArguments == ["upgrade"] {
            let batch = try await forwardedUpgradeAll(
                policySource: policySource, stateCollector: stateCollector, reportSink: reportSink, mirrorGuard: mirrorGuard
            )
            let noTargets = if case .attempted(let attempts) = batch { attempts.isEmpty } else { false }
            return localPresentation(
                HomebrewContainmentLocalUpgradeAllRunner.aggregate(batch),
                command: .upgradeAll,
                noTargets: noTargets,
                logger: logger
            )
        }

        let result = try await HomebrewContainmentLocalInvocationRunner(
            policyProvider: policySource,
            predictor: MacOSHomebrewDependencyPlanPredictor(),
            stateCollector: stateCollector,
            executor: MacOSHomebrewFixedOperationExecutor(),
            reportSink: reportSink,
            reportLatch: DarwinHomebrewContainmentReportLatch(),
            invocationGate: localChangeInvocationGate(),
            mirrorAdmission: mirrorGuard
        ).run(commandArguments: commandArguments, executionID: UUID())
        // Recording is deliberately after the containment execution and is
        // best-effort. Its failure cannot alter the brew mutation result. An
        // upgrade with nothing to upgrade ran nothing and records nothing.
        if result.localAnswer != .alreadyCurrent, result.localAnswer != .notInstalled {
            BrewCommandTelemetryRecorder(
                directory: URL(fileURLWithPath: "/private/var/db/brewmdm", isDirectory: true)
            ).recordContainmentInvocation(
                commandArguments: commandArguments,
                outcome: result.outcome
            )
        }
        let command = commandArguments.first.flatMap { BrewMDMEndpointLogLocalCommand(rawValue: $0) }
        return localPresentation(result, command: command, logger: logger)
    }

    /// A forwarded `brew update`: native update under the lease, with every
    /// package it brings in checked against the verified policy.
    private static func forwardedUpdate(
        policySource: BrewMDMContainmentPolicyContextSource,
        stateCollector: HomebrewInventoryAuthoritativeStateCollector,
        processRunner: MacOSHomebrewProcessRunner
    ) async throws -> HomebrewContainmentExecutionResult {
        let result = try await HomebrewContainmentLocalUpdateRunner(
            policyProvider: policySource,
            stateCollector: stateCollector,
            updater: processRunner,
            reportLatch: DarwinHomebrewContainmentReportLatch(),
            invocationGate: localChangeInvocationGate()
        ).run()
        // Best-effort command telemetry, only once native update ran.
        if !result.reportDeliveryPending,
           [.executedContained, .executionFailedContained, .containmentBreach, .containmentUnknown]
            .contains(result.outcome)
        {
            BrewCommandTelemetryRecorder(
                directory: URL(fileURLWithPath: "/private/var/db/brewmdm", isDirectory: true)
            ).record(command: "update", arguments: [])
        }
        return result
    }

    /// A forwarded `brew upgrade` with no operand: each outdated formula as
    /// its own coordinator upgrade, each recorded like a local invocation.
    private static func forwardedUpgradeAll(
        policySource: BrewMDMContainmentPolicyContextSource,
        stateCollector: HomebrewInventoryAuthoritativeStateCollector,
        reportSink: HomebrewContainmentOneShotReportSink,
        mirrorGuard: HomebrewMirrorLocalGuard
    ) async throws -> HomebrewContainmentLocalUpgradeBatch {
        let batch = try await HomebrewContainmentLocalUpgradeAllRunner(
            stateCollector: stateCollector,
            operationRunner: HomebrewContainmentCoordinator(
                policyProvider: policySource,
                predictor: MacOSHomebrewDependencyPlanPredictor(),
                stateCollector: stateCollector,
                executor: MacOSHomebrewFixedOperationExecutor(),
                reportSink: reportSink,
                reportLatch: DarwinHomebrewContainmentReportLatch(),
                mirrorAdmission: mirrorGuard
            ),
            invocationGate: localChangeInvocationGate()
        ).run()
        let recorder = BrewCommandTelemetryRecorder(
            directory: URL(fileURLWithPath: "/private/var/db/brewmdm", isDirectory: true)
        )
        for attempt in batch.attempts where !attempt.result.reportDeliveryPending {
            recorder.recordContainmentInvocation(
                commandArguments: ["upgrade", attempt.target.kind.rawValue, attempt.target.identity],
                outcome: attempt.result.outcome
            )
        }
        return batch
    }

    /// A user's forwarded change waits a bounded time for a scheduled check
    /// to release the lock, then runs; a real clash still reports busy
    /// (macos-agent #668). The scheduled run itself never waits.
    private static func localChangeInvocationGate() -> DarwinHomebrewContainmentInvocationGate {
        DarwinHomebrewContainmentInvocationGate(
            waitingUpTo: DarwinHomebrewContainmentInvocationGate.localChangeWaitLimit
        )
    }

    /// The closed presentation and terminal log record every local run shares.
    private static func localPresentation(
        _ result: HomebrewContainmentExecutionResult,
        command: BrewMDMEndpointLogLocalCommand?,
        noTargets: Bool = false,
        logger: any BrewMDMEndpointLogging
    ) -> ContainmentCommandPresentation {
        let presentation = HomebrewContainmentCommandPresentation(result: result)
        let fleetDenied = result.localWritesDenied && !result.reportDeliveryPending
        logger.record(BrewMDMEndpointLogRecord(
            component: .containment,
            event: .containmentTerminal,
            stage: fleetDenied ? .admission : nil,
            disposition: localDisposition(for: result, noTargets: noTargets),
            localCommand: command
        ))
        return ContainmentCommandPresentation(
            standardOutput: presentation.standardOutput,
            exitStatus: presentation.exitStatus
        )
    }

    private static func scheduledDisposition(
        for result: HomebrewContainmentScheduledResult
    ) -> BrewMDMEndpointLogDisposition {
        switch result {
        case .contained:
            .executedContained
        case .policyUnavailableOrStale:
            .policyUnavailableOrCorrupt
        case .stateUnavailable:
            .stateUnavailable
        case .requiredCaskInstallUnavailable:
            .requiredCaskInstallUnavailable
        case .operationFailedClosed:
            .operationFailedClosed
        case .reportDeliveryPending:
            .reportPending
        }
    }

    private static func localDisposition(
        for result: HomebrewContainmentExecutionResult,
        noTargets: Bool
    ) -> BrewMDMEndpointLogDisposition {
        guard !result.reportDeliveryPending else { return .reportPending }
        // A fleet refusal has no denied target. An empty upgrade has no execution.
        if result.localWritesDenied { return .denied }
        if noTargets || result.localAnswer == .alreadyCurrent { return .completed }
        if result.localAnswer == .notInstalled { return .operationFailedClosed }
        switch result.outcome {
        case .policyUnavailableOrCorrupt:
            return .policyUnavailableOrCorrupt
        case .targetDenied:
            return .targetDenied
        case .predictionUnavailableOrAmbiguous:
            return .predictionUnavailableOrAmbiguous
        case .predictedMemberDenied:
            return .predictedMemberDenied
        case .preStateChanged:
            return .preStateChanged
        case .executedContained:
            return .executedContained
        case .executedWithAdmittedDivergence:
            return .executedWithAdmittedDivergence
        case .executionFailedContained:
            return .executionFailedContained
        case .containmentBreach:
            return .containmentBreach
        case .containmentUnknown:
            return .containmentUnknown
        }
    }

    private static func refreshPolicy(
        store: DarwinAtomicPolicyTrustStore
    ) async throws {
        let identity = try await validatedIdentity()
        let origin = try canonicalOrigin(identity.binding.origin)
        let direct = DirectPolicyRefreshAdapter {
            _ = try await PolicyRefreshClient(
                sessionAcquirer: ContainmentSessionAcquirer(
                    binding: identity.binding,
                    signingKey: identity.signingKey
                ),
                transport: URLSessionAgentHTTPTransport(baseOrigin: origin),
                store: store
            ).refresh(authority: try identity.binding.policyBootstrapAuthority())
        }
        guard let configuration = try? BrewMDMContainmentPolicyRefreshLaunchConfiguration.make(
            signingInfo: BrewMDMSecuritySelfSigningInfoProvider()
        ) else {
            try await direct.refreshPolicy()
            return
        }
        let daemon = BrewMDMContainmentDaemonPolicyRefreshAdapter(
            client: BrewMDMDaemonPolicyRefreshClient(
                machServiceName: configuration.machServiceName,
                daemonIdentity: configuration.daemonIdentity
            )
        )
        try await BrewMDMContainmentPolicyRefreshCoordinator(
            daemon: daemon,
            direct: direct
        ).refresh()
    }

    private static func currentPolicyContext(
        store: DarwinAtomicPolicyTrustStore
    ) async throws -> PolicyEnforcementContext {
        let identity = try await validatedIdentity()
        return try await PolicyTrustManager(store: store).enforcementContext(
            authority: try identity.binding.policyBootstrapAuthority()
        )
    }

    /// The open default for a device the control plane reports has no policy
    /// (macos-agent #665). It reads only the stored verified trust.
    private static func openDefaultPolicyContext(
        store: DarwinAtomicPolicyTrustStore
    ) async throws -> PolicyEnforcementContext {
        let identity = try await validatedIdentity()
        return try await PolicyTrustManager(store: store).openDefaultEnforcementContext(
            authority: try identity.binding.policyBootstrapAuthority()
        )
    }

    private static func makeReportSink() -> HomebrewContainmentOneShotReportSink {
        HomebrewContainmentOneShotReportSink { report in
            let identity = try await validatedIdentity()
            let origin = try canonicalOrigin(identity.binding.origin)
            let credential = try await ProductionBrewMDMDeviceSessionMinter().mint(
                binding: identity.binding,
                signingKey: identity.signingKey
            )
            let response = try await URLSessionAgentHTTPTransport(
                baseOrigin: origin
            ).containment(
                body: try encodeHomebrewContainmentReportTransportV1(report),
                credential: credential
            )
            guard response.statusCode == 200 else {
                throw ContainmentCompositionError.unavailable
            }
            try validateHomebrewContainmentReportReceiptV1(
                response.body,
                executionID: report.executionId
            )
        }
    }

    private static func validatedIdentity() async throws -> ContainmentIdentity {
        let signingKey = try await DarwinBrewMDMDaemonDeviceIdentityKeyProvider()
            .loadOrCreateSigningKey()
        let publicKey = try await signingKey.publicKeyX963()
        let binding = try DarwinBrewMDMEnrollmentBindingStore().read(
            verifyingWith: publicKey
        )
        guard Data(SHA256.hash(data: publicKey))
            == binding.keyFingerprint
        else {
            throw ContainmentCompositionError.unavailable
        }
        // Every policy decision passes here first, so it is set before Homebrew runs.
        ManagedTapTrustEnrolment.use(try binding.policyBootstrapAuthority())
        return ContainmentIdentity(binding: binding, signingKey: signingKey)
    }

    private static func canonicalOrigin(_ value: String) throws -> URL {
        guard let origin = URL(string: value), origin.absoluteString == value else {
            throw ContainmentCompositionError.unavailable
        }
        return origin
    }
}

private struct ContainmentCommandPresentation {
    let standardOutput: String
    let exitStatus: Int32
}

private struct ContainmentIdentity: Sendable {
    let binding: BrewMDMEnrollmentBinding
    let signingKey: any DeviceIdentitySigningKey
}

private actor FreshContainmentPolicyProvider:
    HomebrewPolicyEnforcementContextProviding
{
    private let refresh: @Sendable () async throws -> Void
    private let current: @Sendable () async throws -> PolicyEnforcementContext
    private var refreshing: Task<Void, Error>?

    init(
        refresh: @escaping @Sendable () async throws -> Void,
        current: @escaping @Sendable () async throws -> PolicyEnforcementContext
    ) {
        self.refresh = refresh
        self.current = current
    }

    func enforcementContext() async throws -> PolicyEnforcementContext {
        if let refreshing {
            try await refreshing.value
        } else {
            let task = Task { try await refresh() }
            refreshing = task
            try await task.value
        }
        // Re-read the atomically published record at each coordinator gate so
        // a concurrent verified policy transition cannot be hidden by this
        // process's successful initial refresh.
        return try await current()
    }
}

private struct ContainmentSessionAcquirer: DeviceSessionAcquiring {
    let binding: BrewMDMEnrollmentBinding
    let signingKey: any DeviceIdentitySigningKey

    func acquireSession() async throws -> DeviceSessionCredential {
        try await ProductionBrewMDMDeviceSessionMinter().mint(
            binding: binding,
            signingKey: signingKey
        )
    }
}

private struct DirectPolicyRefreshAdapter: BrewMDMContainmentPolicyRefreshing {
    let operation: @Sendable () async throws -> Void

    init(operation: @escaping @Sendable () async throws -> Void) {
        self.operation = operation
    }

    func refreshPolicy() async throws { try await operation() }
}

private enum ContainmentCompositionError: Error {
    case unavailable
}

private func currentUnixSeconds() -> UInt64 {
    let seconds = Date().timeIntervalSince1970
    return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
}

private func currentUnixNanoseconds() -> UInt64 {
    let nanoseconds = Date().timeIntervalSince1970 * 1_000_000_000
    return nanoseconds >= 0 && nanoseconds <= Double(UInt64.max)
        ? UInt64(nanoseconds.rounded(.down)) : 0
}
