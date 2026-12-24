import BrewMDMDaemon
import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMDiagnostics
import BrewMDMEndpointLogStreaming
import BrewMDMInventoryCollector
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Darwin
import Dispatch
import Foundation
import os

/// One on-demand read for the Companion. Do not queue overlapping window reads
/// or publish a result from a previous local enrollment binding.
actor BrewMDMDaemonSetupProgressReader {
  private let now: @Sendable () -> SuspendingClock.Instant
  private let fetch: @Sendable () async throws -> AgentHTTPResponse?
  private var retry: BackgroundPollBackoff
  private var nextRead: SuspendingClock.Instant?
  private var reading = false

  init(custodian: BrewMDMEnrollmentCustodian) {
    self.init {
      let context = try await custodian.verifiedReportingContext()
      let transport = try URLSessionAgentHTTPTransport(baseOrigin: context.origin)
      let credential = try await custodian.acquireSession()
      let result = try await transport.setupProgress(credential: credential)
      if result.statusCode == 200 {
        guard try await custodian.verifiedReportingContext().binding == context.binding else { return nil }
      }
      return result
    }
  }

  init(
    now: @escaping @Sendable () -> SuspendingClock.Instant = { .now },
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
    fetch: @escaping @Sendable () async throws -> AgentHTTPResponse?
  ) {
    self.now = now
    self.fetch = fetch
    retry = BackgroundPollBackoff(floor: Double(CompanionAppRuntimeLimitsV1.statusRefreshIntervalSeconds), random: random)
  }

  func read() async -> BrewMDMSetupProgress? {
    guard !reading else { return nil }
    if let nextRead, now() < nextRead { return nil }
    reading = true
    defer { reading = false }

    do {
      guard let result = try await fetch() else { return nil }
      if result.statusCode == 429 || (500...599).contains(result.statusCode) {
        let minimum = ReportingRetryPolicy(random: { 0 }).delay(forRetryOrdinal: 1, retryAfter: result.retryAfter)
        nextRead = now() + max(retry.failure(), .seconds(minimum))
        return nil
      }
      retry.reset()
      nextRead = nil
      guard result.statusCode == 200 else { return nil }
      return try BrewMDMSetupProgress.decodeServerResponse(result.body)
    } catch is CancellationError {
      return nil
    } catch {
      nextRead = now() + retry.failure()
      return nil
    }
  }
}

private struct SystemHomebrewInventoryClock: HomebrewInventoryClock {
  func now() async -> Date { Date() }
}

enum RuntimeStartupHealth: Equatable, Sendable {
  case runtimeNotStarted
  case runtimeStarted

  var snapshot: BrewMDMDaemonStatusSnapshot {
    switch self {
    case .runtimeNotStarted:
      BrewMDMDaemonStatusSnapshot(state: .failedClosed)
    case .runtimeStarted:
      BrewMDMDaemonStatusSnapshot(state: .enrolled)
    }
  }
}

enum CommandObservationRuntimeStartup {
  static func declineMessage(for status: BrewCommandUserOriginStatus) -> String {
    precondition(status != .available)
    return "event=command-observation-runtime-declined status=\(status.rawValue) remedy=repair-command-observation-handoff"
  }
}

enum DaemonRuntimeSurfaceStartup: Equatable, Sendable {
  case start(policyAssigned: Bool)
  /// Policy could not be refreshed. Work that needs no policy starts anyway.
  case startAwaitingPolicy
  case retry

  init(_ outcome: BrewMDMDaemonPolicyConvergenceOutcome) {
    switch outcome {
    case .converged(let policyAssigned):
      self = .start(policyAssigned: policyAssigned)
    case .notConverging:
      self = .startAwaitingPolicy
    case .cancelled:
      self = .retry
    }
  }
}

struct DaemonStartupRecovery: Sendable {
  typealias Sleep = @Sendable (Duration) async throws -> Void

  let retryDelay: Duration
  private let random: @Sendable () -> Double
  private let sleep: Sleep

  init(
    retryDelay: Duration = .seconds(30),
    random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
  ) {
    precondition(retryDelay > .zero)
    self.retryDelay = retryDelay
    self.random = random
    self.sleep = sleep
  }

  func acquire<Value: Sendable>(
    attempt: @escaping @Sendable () async throws -> Value,
    beforeRetry: @escaping @Sendable () async -> Void = {},
    updateHealth: @escaping @Sendable (RuntimeStartupHealth) async -> Void
  ) async -> Value? {
    while !Task.isCancelled {
      do {
        let value = try await attempt()
        await updateHealth(.runtimeStarted)
        return value
      } catch is CancellationError {
        return nil
      } catch is any RuntimeStartupHealthPreservingError {
        await beforeRetry()
        do {
          try await sleep(retryDelay * (1 + random() / 4))
        } catch {
          return nil
        }
      } catch {
        await updateHealth(.runtimeNotStarted)
        await beforeRetry()
        do {
          try await sleep(retryDelay * (1 + random() / 4))
        } catch {
          return nil
        }
      }
    }
    return nil
  }
}

/// Work that policy controls: remote operations, policy scripts and tap trust. When startup
/// got no policy answer, this work waits here until a refresh gets one. Inventory, reporting
/// and agent updates do not wait.
struct DaemonPolicyGatedWork: Sendable {
  let recovery: DaemonStartupRecovery

  func run(
    awaitingPolicy: Bool,
    refresh: @escaping @Sendable () async throws -> Void,
    beforeRetry: @escaping @Sendable () async -> Void = {},
    work: @Sendable () async -> Void
  ) async {
    if awaitingPolicy {
      // The status store clears the fault itself when a refresh is answered.
      let answered: Void? = await recovery.acquire(
        attempt: refresh, beforeRetry: beforeRetry, updateHealth: { _ in }
      )
      guard answered != nil else { return }
    }
    guard !Task.isCancelled else { return }
    await work()
  }
}

protocol RuntimeStartupHealthPreservingError: Error {}

/// A Mac waiting for its enrolment configuration has not failed to start. The custodian has
/// already reported "not configured", and the next attempt reads the configuration again
/// after the retry delay.
extension BrewMDMEnrollmentNotConfigured: RuntimeStartupHealthPreservingError {}

private enum DaemonStartupRecoveryError: RuntimeStartupHealthPreservingError {
  case policyDidNotConverge
}

final class DaemonTerminationCoordinator: @unchecked Sendable {
  typealias RuntimeCancellation = @Sendable () -> Void
  typealias GracefulShutdown = @Sendable () async -> Void
  typealias CompletionAction = @Sendable () -> Void

  private let lock = NSLock()
  private let cancelRuntime: RuntimeCancellation
  private let gracefulShutdown: GracefulShutdown
  private let complete: CompletionAction
  private var signalSource: DispatchSourceSignal?
  private var terminationStarted = false

  init(
    cancelRuntime: @escaping RuntimeCancellation,
    gracefulShutdown: @escaping GracefulShutdown,
    complete: @escaping CompletionAction
  ) {
    self.cancelRuntime = cancelRuntime
    self.gracefulShutdown = gracefulShutdown
    self.complete = complete
  }

  func installSignalSource() {
    _ = Darwin.signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    source.setEventHandler { [weak self] in self?.receiveTermination() }

    lock.lock()
    guard signalSource == nil else {
      lock.unlock()
      return
    }
    signalSource = source
    lock.unlock()
    source.resume()
  }

  func receiveTermination() {
    lock.lock()
    guard !terminationStarted else {
      lock.unlock()
      return
    }
    terminationStarted = true
    let cancelRuntime = cancelRuntime
    let gracefulShutdown = gracefulShutdown
    let complete = complete
    lock.unlock()

    Task {
      cancelRuntime()
      await gracefulShutdown()
      complete()
    }
  }
}

actor DaemonObservationRuntimeTermination {
  private var task: Task<Void, Never>?
  private var terminationRequested = false

  func start(_ operation: @escaping @Sendable () async -> Void) {
    guard !terminationRequested else { return }
    let task = Task { await operation() }
    self.task = task
  }

  func terminate() async {
    terminationRequested = true
    task?.cancel()
    await task?.value
    task = nil
  }
}

guard let account = getpwuid(geteuid()) else {
  exit(EX_NOUSER)
}

private let accountName = String(cString: account.pointee.pw_name)
private let launchResult = BrewMDMDaemonLaunchGate.validate(
  effectiveUserID: geteuid(),
  accountName: accountName
)

guard launchResult == .allowed else {
  exit(EX_NOPERM)
}

let statusConfiguration: BrewMDMDaemonStatusLaunchConfiguration
do {
  statusConfiguration = try BrewMDMDaemonStatusLaunchConfiguration.make(
    signingInfo: BrewMDMSecuritySelfSigningInfoProvider()
  )
} catch {
  exit(EX_CONFIG)
}

let statusStore = BrewMDMDaemonStatusStore(
  endpointLogStatusStore: BrewMDMEndpointLogStatusStore()
)
let endpointLogRecorder = BrewMDMEndpointLogStreamRecorderCell()
let endpointLogger = BrewMDMEndpointLogStreamingLogger(
  base: DarwinDiagnosticsLevelLogger(
    component: .daemon,
    base: BrewMDMSystemEndpointLogger(),
    now: currentUnixSeconds
  ),
  recorder: endpointLogRecorder
)
endpointLogger.record(.init(component: .daemon, event: .daemonStarted))
endpointLogger.record(.init(
  component: .daemon,
  event: .compiledProtocolRevision,
  protocolRevision: BrewMDMAgentBuild.compiledProtocolRevision
))
let configurationReader = DarwinBrewMDMEnrollmentConfigurationReader()
let bindingStore = DarwinBrewMDMEnrollmentBindingStore()
let policyStore = DarwinAtomicPolicyTrustStore()
let deviceIdentityKeyProvider: DarwinBrewMDMDaemonDeviceIdentityKeyProvider
do {
  deviceIdentityKeyProvider = try DarwinBrewMDMDaemonDeviceIdentityKeyProvider()
} catch {
  exit(EX_CONFIG)
}
endpointLogger.record(.init(
  component: .daemon,
  event: .enrollmentIdentityProvider,
  enrollmentOrigin: .managedConfiguration,
  keyProvider: .rootHelper
))
let custodian = BrewMDMEnrollmentCustodian(
  configurationReader: configurationReader,
  keyProvider: deviceIdentityKeyProvider,
  enrollmentStarter: ProductionBrewMDMEnrollmentStarter(),
  preauthorisationConsumer: DarwinBrewMDMPreauthorisationConsumer(),
  bindingStore: bindingStore,
  sessionMinter: ProductionBrewMDMDeviceSessionMinter(),
  statusUpdater: statusStore,
  logger: endpointLogger
)
let catalogueSubmitter = BrewMDMDaemonSelfInstallSubmitter(
  custodian: custodian,
  logger: endpointLogger
)
let policyRefreshPerformer = BrewMDMDaemonPolicyRefreshPerformer(
  refresher: HomebrewRemotePolicyRefresher(
    custodian: custodian,
    bindingStore: bindingStore,
    store: policyStore,
    keyProvider: deviceIdentityKeyProvider,
    statusStore: statusStore
  )
)
let policyRefreshListener = BrewMDMDaemonPolicyRefreshListener(
  machServiceName: statusConfiguration.policyRefreshConfiguration.machServiceName,
  clientIdentity: statusConfiguration.policyRefreshConfiguration.clientIdentity,
  performer: policyRefreshPerformer
)
let diagnosticsLogReader = BrewMDMDaemonDiagnosticsLogReader()
let localHomebrewRunner = BrewMDMDaemonLocalHomebrewRunner()
let localHomebrewReader = BrewMDMDaemonLocalHomebrewReader()
let noticesService = BrewMDMDaemonCompanionNotices(custodian: custodian)
private let setupProgressReader = BrewMDMDaemonSetupProgressReader(custodian: custodian)
let statusListener = BrewMDMDaemonStatusListener(
  machServiceName: statusConfiguration.machServiceName,
  clientIdentities: statusConfiguration.clientIdentities,
  mutationClientIdentity: statusConfiguration.mutationClientIdentity,
  localHomebrewClientIdentity: statusConfiguration.localHomebrewClientIdentity,
  exportedObject: { peer, permitsMutation, permitsLocalHomebrew in
    BrewMDMDaemonStatusService(
      provider: statusStore,
      selfInstallSubmitter: catalogueSubmitter,
      catalogueSubmitter: catalogueSubmitter,
      noticesService: noticesService,
      peer: peer,
      permitsSelfInstall: permitsMutation,
      diagnosticsLog: diagnosticsLogReader,
      diagnosticsPolicyRevision: { policyStore.appliedPolicyRevisionForDiagnostics() },
      readCommandLineTools: {
        let observed = CommandLineToolsProbe.collect()
        let state: BrewMDMCommandLineToolsStatus.State = switch observed.state {
        case .installed: .installed
        case .notInstalled: .notInstalled
        case .incomplete: .incomplete
        case .undetermined: .undetermined
        }
        return .init(state: state, version: observed.version)
      },
      readSetupProgress: { await setupProgressReader.read() },
      readPolicyState: { statusStore.policyState(stored: policyStore.recordForDiagnostics()) },
      localHomebrewRunner: localHomebrewRunner,
      localHomebrewReader: localHomebrewReader,
      permitsLocalHomebrew: permitsLocalHomebrew
    )
  }
)
let inventoryCollector = HomebrewInventoryCollector(
  runner: MacOSHomebrewProcessRunner(),
  clock: SystemHomebrewInventoryClock()
)

ScriptPolicyAdmission.removeLeftovers(in: "/private/var/db/brewmdm")
statusListener.activate()
policyRefreshListener.activate()
let observationRuntimeTermination = DaemonObservationRuntimeTermination()
let daemonRuntime = Task {
  guard
    let agentVersion = Bundle.main.object(
      forInfoDictionaryKey: "CFBundleShortVersionString"
    ) as? String, !agentVersion.isEmpty,
    let endpointUpdateReleaseVersion = Bundle.main.object(
      forInfoDictionaryKey: "BrewMDMEndpointUpdateReleaseVersion"
    ) as? String, !endpointUpdateReleaseVersion.isEmpty
  else {
    statusStore.update(BrewMDMDaemonStatusSnapshot(state: .failedClosed))
    return
  }
  let userOriginRecorder = BrewCommandTelemetryRecorder.userOrigin(
    directory: URL(fileURLWithPath: "/private/var/db/brewmdm", isDirectory: true)
  )
  let runtimeSurfaceStatusJournal = DarwinRuntimeSurfaceStatusJournal.shared
  let startupRecovery = DaemonStartupRecovery()
  let startup = await startupRecovery.acquire(
    attempt: {
      do {
        try await custodian.establishSession()
        try statusStore.recordCheckIn(at: currentUnixSeconds())
        statusStore.update(RuntimeStartupHealth.runtimeNotStarted.snapshot)
        let origin = try await custodian.reportingOrigin()
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
        let runtimeSurfaceStatusReporter = RuntimeSurfaceStatusReporter(
          sessionAcquirer: custodian,
          transport: transport,
          journal: runtimeSurfaceStatusJournal,
          now: currentUnixMilliseconds
        )
        await runtimeSurfaceStatusReporter.flushPending()
        let userOriginReporter = BrewCommandUserOriginReportClient(
          recorder: userOriginRecorder,
          sessionAcquirer: custodian,
          transport: transport
        )
        let policyApplicationAcknowledgementReporter = PolicyApplicationAcknowledgementReporter(
          sessionAcquirer: custodian,
          transport: transport,
          journal: DarwinPolicyApplicationAcknowledgementJournal.shared
        )
        let signingKey = try await deviceIdentityKeyProvider.loadOrCreateSigningKey()
        let binding = try bindingStore.read(verifyingWith: try await signingKey.publicKeyX963())
        let authority = try binding.policyBootstrapAuthority()
        ManagedTapTrustEnrolment.use(authority)
        let versionLockReceiptReporter = VersionLockApplicationReceiptReporter(
          sessionAcquirer: custodian, transport: transport,
          journal: DarwinVersionLockApplicationReceiptJournal.shared,
          identity: try binding.versionLockReceiptIdentity(), signingKey: signingKey
        )
        let policyRefresh = PolicyRefreshClient(
          sessionAcquirer: custodian,
          transport: transport,
          store: policyStore,
          acknowledgementReporter: policyApplicationAcknowledgementReporter,
          versionLockReceiptReporter: versionLockReceiptReporter
        )
        let convergence = BrewMDMDaemonPolicyConvergence(
          statusUpdater: statusStore,
          logger: endpointLogger
        )
        let convergePolicy: @Sendable () async -> DaemonRuntimeSurfaceStartup = {
          await policyApplicationAcknowledgementReporter.flushPending()
          await versionLockReceiptReporter.flushPending()
          return DaemonRuntimeSurfaceStartup(await convergence.run {
            do {
              _ = try await policyRefresh.refresh(authority: authority)
              statusStore.recordPolicyRefresh(failure: nil)
              return .converged(policyAssigned: true)
            } catch let error as PolicyRefreshError {
              statusStore.recordPolicyRefresh(failure: error)
              return BrewMDMDaemonPolicyConvergence.refreshAttempt(for: error)
            } catch is CancellationError {
              return .cancelled
            } catch {
              return .terminalFailure(.policyTrustUnavailable)
            }
          })
        }
        let policyStartup = await convergePolicy()
        guard policyStartup != .retry else {
          throw DaemonStartupRecoveryError.policyDidNotConverge
        }
        try statusStore.recordCheckIn(at: currentUnixSeconds())
        await custodian.releaseEstablishedSession()
        // Throws when this enrolment has no accepted policy.
        let presentAcceptedPolicy: @Sendable () async throws -> Void = {
          let enforcementContext = try await PolicyTrustManager(store: policyStore)
            .enforcementContext(authority: authority)
          try statusStore.recordAdministratorContact(
            try await VerifiedPolicyAdministratorContactPresentationProvider(
              store: policyStore
            ).administratorContact(enforcementContext: enforcementContext)
          )
          endpointLogger.record(.init(
            component: .daemon,
            event: .policyTrustRoots,
            policyTrustRoots: .pinnedPolicyRoot
          ))
        }
        switch policyStartup {
        case .start(policyAssigned: true):
          try await presentAcceptedPolicy()
        case .startAwaitingPolicy:
          // The last accepted policy, if this enrolment has one.
          try? await presentAcceptedPolicy()
        case .start(policyAssigned: false), .retry:
          break
        }
        let refreshAwaitedPolicy: @Sendable () async throws -> Void = {
          await runtimeSurfaceStatusReporter.flushPending()
          guard case .start(let policyAssigned) = await convergePolicy() else {
            throw DaemonStartupRecoveryError.policyDidNotConverge
          }
          if policyAssigned { try? await presentAcceptedPolicy() }
        }
        // Read for each scan and collection: the first policy can arrive after startup.
        let policyCatalogue = HomebrewInventoryPolicyCatalogue {
          try await PolicyTrustManager(store: policyStore)
            .enforcementContext(authority: authority).catalogueFormulaIdentities
        }
        let reportedSignatureLatch = HomebrewInventoryReportedSignatureLatch()
        let dependencyEdgeBuffer = HomebrewDependencyEdgePublicationBuffer()
        let dependencyEdgeCollector = HomebrewDependencyEdgeCollector(
          runner: MacOSHomebrewProcessRunner(),
          clock: SystemHomebrewInventoryClock()
        )
        let customAttributeReporter = CustomAttributeReportClient(
          sessionAcquirer: custodian,
          transport: transport,
          now: { ISO8601DateFormatter().string(from: Date()) }
        )
        let dependencyEdgesReporter = HomebrewDependencyEdgesReportClient(
          collect: {
            try await dependencyEdgeCollector.collect(
              inventoryFormulae: await dependencyEdgeBuffer.consume()
            )
          },
          sessionAcquirer: custodian,
          transport: transport
        )
        let inventoryReporter = HomebrewInventoryReportClient(
          collect: {
            let catalogue = await policyCatalogue.identities()
            let snapshot = try await HomebrewInventoryCollectionLoggingBoundary(
              logger: endpointLogger
            ).collect {
              try await inventoryCollector.collect(
                agentVersion: agentVersion,
                catalogueFormulaIdentities: catalogue
              )
            }
            try statusStore.recordInstalledVersions(
              brewMDMDaemonInstalledVersionProjection(snapshot.content.installed) ?? []
            )
            await reportedSignatureLatch.record(snapshot.content.installed, catalogue: catalogue)
            await dependencyEdgeBuffer.record(snapshot)
            return snapshot
          },
          sessionAcquirer: custodian,
          transport: transport
        )
        let deviceFactsReporter = DeviceFactsReportClient(
          macOSCollector: MacOSDeviceFactsCollector(),
          sessionAcquirer: custodian,
          transport: transport
        )
        return (
          policyCatalogue,
          reportedSignatureLatch,
          dependencyEdgeBuffer,
          inventoryReporter,
          dependencyEdgesReporter,
          customAttributeReporter,
          deviceFactsReporter,
          userOriginReporter,
          runtimeSurfaceStatusReporter,
          policyStartup == .startAwaitingPolicy,
          refreshAwaitedPolicy
        )
      } catch {
        await custodian.releaseEstablishedSession()
        throw error
      }
    },
    beforeRetry: {
      await recordRuntimeSurfaceStatus(
        .startupRetrying,
        journal: runtimeSurfaceStatusJournal,
        now: currentUnixMilliseconds
      )
    },
    updateHealth: { health in statusStore.update(health.snapshot) }
  )
  guard let startup else { return }
  let (
    policyCatalogue,
    reportedSignatureLatch,
    _,
    inventoryReporter,
    dependencyEdgesReporter,
    customAttributeReporter,
    deviceFactsReporter,
    userOriginReporter,
    runtimeSurfaceStatusReporter,
    awaitingPolicy,
    refreshAwaitedPolicy
  ) = startup
  let inventoryPublisher = HomebrewInventoryPublicationPublisher(
    report: { scanned in
      await reportedSignatureLatch.clear()
      _ = try await inventoryReporter.report()
      let reported = await reportedSignatureLatch.consume()
      if let scanned, let reported, scanned != reported {
        Logger(
          subsystem: BrewMDMSystemEndpointLogger.subsystem,
          category: BrewMDMEndpointLogComponent.daemon.rawValue
        ).info("event=inventory-scan-differs-from-upload")
      }
      return reported
    },
    dependencyEdgesReport: { try await dependencyEdgesReporter.report() },
    customAttributeReport: { try await customAttributeReporter.report() },
    statusStore: statusStore,
    logger: endpointLogger,
    now: currentUnixSeconds
  )
  let inventoryChangeMonitor = HomebrewInventoryChangeMonitor(
    catalogue: policyCatalogue,
    publisher: inventoryPublisher,
    logger: endpointLogger
  )
  await observationRuntimeTermination.start {
    await BrewCommandObservationRuntime(
      makeReceiver: {
        do {
          return try BrewCommandObservationSocket().makeReceiver()
        } catch {
          endpointLogger.record(.init(
            component: .daemon,
            event: .commandObservationSocketBindFailed,
            errorType: .init(error: error)
          ))
          return nil
        }
      },
      recorder: userOriginRecorder,
      statusProvider: {
        (try? DarwinBrewCommandPathShimFileSystem().userOriginStatus()) ?? .shimInvalid
      },
      report: { status in await userOriginReporter.reportBestEffort(status: status) },
      reportRuntimeSurfaceDecline: { status in
        Logger(
          subsystem: BrewMDMSystemEndpointLogger.subsystem,
          category: BrewMDMEndpointLogComponent.daemon.rawValue
        ).error("\(CommandObservationRuntimeStartup.declineMessage(for: status), privacy: .public)")
      }
    ).run()
  }
  await inventoryChangeMonitor.publishStartupInventory()
  let inventoryChangeTask = Task { await inventoryChangeMonitor.run() }
  let deviceFactsTask = Task { await publishDeviceFacts(report: { try await deviceFactsReporter.report() }) }
  let appObservationTask = Task { await runAppObservationReporting(custodian: custodian) }
  // Endpoint-log setup has its own optional task. Descriptor/key/outbox work
  // cannot delay policy convergence, startup inventory, or operation handling.
  let endpointLogStreamTask = Task {
    await runEndpointLogStream(
      recorder: endpointLogRecorder,
      keyProvider: deviceIdentityKeyProvider,
      custodian: custodian,
      statusStore: statusStore
    )
  }
  let endpointUpdateTask = Task {
    await BrewMDMDaemonEndpointUpdateComposition(
      agentVersion: agentVersion,
      installedReleaseVersion: endpointUpdateReleaseVersion,
      developerTeamIdentifier: statusConfiguration.mutationClientIdentity.teamIdentifier,
      custodian: custodian,
      logger: endpointLogger,
      now: currentUnixSeconds
    ).run()
  }
  await DaemonPolicyGatedWork(recovery: startupRecovery).run(
    awaitingPolicy: awaitingPolicy,
    refresh: refreshAwaitedPolicy,
    beforeRetry: {
      await recordRuntimeSurfaceStatus(
        .startupRetrying,
        journal: runtimeSurfaceStatusJournal,
        now: currentUnixMilliseconds
      )
    },
    work: {
      let operations = HomebrewRemoteOperationComposition(
        agentVersion: agentVersion,
        custodian: custodian,
        bindingStore: bindingStore,
        keyProvider: deviceIdentityKeyProvider,
        policyStore: policyStore,
        inventoryCollector: inventoryCollector,
        statusStore: statusStore,
        inventoryChangeMonitor: inventoryChangeMonitor,
        logger: endpointLogger
      )
      await withTaskGroup(of: Void.self) { group in
        group.addTask { await runtimeSurfaceStatusReporter.recordAndDeliver(.surfacesReady) }
        await operations.run()
        group.cancelAll()
      }
    }
  )
  endpointUpdateTask.cancel()
  await endpointUpdateTask.value
  endpointLogStreamTask.cancel()
  await endpointLogStreamTask.value
  appObservationTask.cancel()
  await appObservationTask.value
  deviceFactsTask.cancel()
  await deviceFactsTask.value
  inventoryChangeTask.cancel()
  await inventoryChangeTask.value
  await observationRuntimeTermination.terminate()
}
let terminationCoordinator = DaemonTerminationCoordinator(
  cancelRuntime: { daemonRuntime.cancel() },
  gracefulShutdown: { await observationRuntimeTermination.terminate() },
  complete: { exit(EXIT_SUCCESS) }
)
terminationCoordinator.installSignalSource()
withExtendedLifetime(
  (statusListener, policyRefreshListener, statusStore, custodian, catalogueSubmitter,
   policyRefreshPerformer, inventoryCollector, terminationCoordinator)
) {
  dispatchMain()
}

@Sendable private func currentUnixSeconds() -> UInt64 {
  let seconds = Date().timeIntervalSince1970
  return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
}

@Sendable private func currentUnixMilliseconds() -> UInt64 {
  let milliseconds = Date().timeIntervalSince1970 * 1_000
  return milliseconds >= 0 ? UInt64(milliseconds.rounded(.down)) : 0
}

@Sendable private func currentUnixNanoseconds() -> UInt64 {
  let nanoseconds = Date().timeIntervalSince1970 * 1_000_000_000
  return nanoseconds >= 0 && nanoseconds <= Double(UInt64.max)
    ? UInt64(nanoseconds.rounded(.down)) : 0
}

private func runEndpointLogStream(
  recorder: BrewMDMEndpointLogStreamRecorderCell,
  keyProvider: DarwinBrewMDMDaemonDeviceIdentityKeyProvider,
  custodian: BrewMDMEnrollmentCustodian,
  statusStore: BrewMDMDaemonStatusStore
) async {
  guard let outbox = await acquireEndpointLogStream(construct: {
    await constructEndpointLogStream(
      recorder: recorder,
      keyProvider: keyProvider,
      statusStore: statusStore
    )
  }) else { return }
  let origin: URL
  do {
    origin = try await endpointLogReportingOrigin(custodian)
  } catch {
    return
  }
  let transport: URLSessionAgentHTTPTransport
  do {
    transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
  } catch {
    return
  }
  let composition = BrewMDMDaemonEndpointLogStreamComposition(
    outbox: outbox,
    sessionAcquirer: custodian,
    transport: transport,
    statusStore: statusStore,
    now: currentUnixSeconds
  )
  await composition.run()
}

@Sendable func constructEndpointLogStream(
  recorder: BrewMDMEndpointLogStreamRecorderCell,
  keyProvider: DarwinBrewMDMDaemonDeviceIdentityKeyProvider,
  statusStore: BrewMDMDaemonStatusStore
) async -> EndpointLogStreamOutbox? {
  await constructOptionalEndpointLogStream({
    let signingKey = try await keyProvider.loadOrCreateSigningKey()
    let outbox = try EndpointLogStreamOutbox(
      location: BrewMDMEndpointLogStreamStore.location,
      signingKey: signingKey
    )
    await recorder.install(
      await outbox.makeRecorder(
        now: currentUnixSeconds,
        unixNanoseconds: currentUnixNanoseconds
      )
    )
    return outbox
  }, persistentFailure: {
    publishEndpointLogStreamConstructionFailure(to: statusStore)
  })
}

private func endpointLogReportingOrigin(
  _ custodian: BrewMDMEnrollmentCustodian
) async throws -> URL {
  var retrySeconds = UInt64(EndpointLogStreamLimitsV1.retryInitialDelaySeconds)
  while !Task.isCancelled {
    do {
      return try await custodian.reportingOrigin()
    } catch let error as DeviceSessionAcquisitionError {
      switch error {
      case .cancelled:
        throw CancellationError()
      case .terminal:
        throw error
      case .retryable(let retryAfter):
        let delay = DaemonRetryDelay.seconds(
          retrySeconds, maximum: UInt64(EndpointLogStreamLimitsV1.retryMaximumDelaySeconds), minimum: retryAfter?.delaySeconds ?? 0)
        let doubled = retrySeconds.multipliedReportingOverflow(by: 2)
        retrySeconds = min(
          doubled.overflow ? .max : doubled.partialValue,
          UInt64(EndpointLogStreamLimitsV1.retryMaximumDelaySeconds)
        )
        try await Task.sleep(for: .seconds(Int64(delay)))
      }
    }
  }
  throw CancellationError()
}

func publishDeviceFacts(
  report: @Sendable () async throws -> Void,
  random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
  sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0, tolerance: .seconds(10)) }
) async {
  var retry = BackgroundPollBackoff(floor: 300, random: random)
  while !Task.isCancelled {
    let delay: Duration
    do {
      try await report()
      retry.reset()
      delay = .seconds(6 * 60 * 60)
    } catch is CancellationError {
      return
    } catch DeviceFactsReportError.cancelled {
      return
    } catch {
      delay = retry.failure()
    }
    do {
      try await sleep(delay)
    } catch {
      return
    }
  }
}

private func runAppObservationReporting(
  custodian: BrewMDMEnrollmentCustodian
) async {
  var activeOrigin: URL?
  var reporter: AppObservationReportClient?
  while !Task.isCancelled {
    let delay: Duration
    do {
      let context = try await custodian.verifiedReportingContext()
      if activeOrigin != context.origin || reporter == nil {
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: context.origin)
        reporter = AppObservationReportClient(
          currentGeneration: {
            do {
              let current = try await custodian.verifiedReportingContext().binding
              return AppReportingEnrolmentGeneration(
                origin: current.origin,
                instanceID: current.instanceID,
                deviceID: current.deviceID,
                keyID: current.keyID,
                deviceAuthorityVersion: current.deviceAuthorityVersion,
                expectedPolicyKeyEpoch: current.expectedPolicyKeyEpoch
              )
            } catch DeviceSessionAcquisitionError.terminal {
              return nil
            }
          },
          sessionAcquirer: custodian,
          transport: transport,
          pendingAppObserver: DarwinUpgradeSafetyBlockingProcessDetector.pendingAppObserver(),
          patcherProgressObserver: AppAutoPatchProgressCollector(),
          now: currentUnixSeconds
        )
        activeOrigin = context.origin
      }
      if let reporter {
        let summary = try await reporter.reportOnce()
        _ = try await reporter.reportDefinitionFilesOnce()
        switch summary.disposition {
        case .completed where summary.scopesFetched > 0:
          delay = .seconds(120)
        case .completed:
          delay = .seconds(300)
        case .routeUnavailable, .notEnrolled, .generationChanged, .unavailable:
          delay = .seconds(DaemonRetryDelay.seconds(300))
        }
      } else {
        delay = .seconds(DaemonRetryDelay.seconds(300))
      }
    } catch is CancellationError {
      return
    } catch AppObservationReportError.cancelled {
      return
    } catch {
      if let reporter {
        await reporter.reset()
      }
      activeOrigin = nil
      delay = .seconds(DaemonRetryDelay.seconds(300))
    }
    do {
      try await Task.sleep(for: delay)
    } catch {
      return
    }
  }
}
