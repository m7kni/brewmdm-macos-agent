import BrewMDMDaemon
import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMDiagnostics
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

private struct SystemHomebrewInventoryClock: HomebrewInventoryClock {
  func now() async -> Date { Date() }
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

let statusStore = BrewMDMDaemonStatusStore()
let endpointLogger = DarwinDiagnosticsLevelLogger(
  component: .daemon,
  base: BrewMDMSystemEndpointLogger(),
  now: currentUnixSeconds
)
endpointLogger.record(.init(component: .daemon, event: .daemonStarted))
endpointLogger.record(.init(
  component: .daemon,
  event: .compiledProtocolRevision,
  protocolRevision: BrewMDMAgentBuild.compiledProtocolRevision
))
let configurationReader = DarwinBrewMDMEnrollmentConfigurationReader()
let bindingStore = DarwinBrewMDMEnrollmentBindingStore()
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
  bindingStore: bindingStore,
  sessionMinter: ProductionBrewMDMDeviceSessionMinter(),
  statusUpdater: statusStore,
  logger: endpointLogger
)
let catalogueSubmitter = BrewMDMDaemonSelfInstallSubmitter(
  custodian: custodian,
  logger: endpointLogger
)
let statusListener = BrewMDMDaemonStatusListener(
  machServiceName: statusConfiguration.machServiceName,
  clientIdentities: statusConfiguration.clientIdentities,
  mutationClientIdentity: statusConfiguration.mutationClientIdentity,
  exportedObject: { peer, permitsMutation in
    BrewMDMDaemonStatusService(
      provider: statusStore,
      selfInstallSubmitter: catalogueSubmitter,
      catalogueSubmitter: catalogueSubmitter,
      peer: peer,
      permitsSelfInstall: permitsMutation
    )
  }
)
let inventoryCollector = HomebrewInventoryCollector(
  runner: MacOSHomebrewProcessRunner(),
  clock: SystemHomebrewInventoryClock()
)

statusListener.activate()
Task {
  do {
    try await custodian.establishSession()
    try statusStore.recordCheckIn(at: currentUnixSeconds())
  } catch {
    return
  }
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
  let reportedSignatureLatch = HomebrewInventoryReportedSignatureLatch()
  let dependencyEdgeBuffer = HomebrewDependencyEdgePublicationBuffer()
  let inventoryReporter: HomebrewInventoryReportClient
  let dependencyEdgesReporter: HomebrewDependencyEdgesReportClient
  let customAttributeReporter: CustomAttributeReportClient
  let deviceFactsReporter: DeviceFactsReportClient
  let policyStore = DarwinAtomicPolicyTrustStore()
  do {
    let origin = try await custodian.reportingOrigin()
    let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
    let policyApplicationAcknowledgementReporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: custodian,
      transport: transport,
      journal: DarwinPolicyApplicationAcknowledgementJournal.shared
    )
    let authority = try bindingStore.read().policyBootstrapAuthority()
    let policyRefresh = PolicyRefreshClient(
      sessionAcquirer: custodian,
      transport: transport,
      store: policyStore,
      acknowledgementReporter: policyApplicationAcknowledgementReporter
    )
    let convergence = BrewMDMDaemonPolicyConvergence(
      statusUpdater: statusStore,
      logger: endpointLogger
    )
    await policyApplicationAcknowledgementReporter.flushPending()
    let convergenceOutcome = await convergence.run {
      do {
        _ = try await policyRefresh.refresh(authority: authority)
        return .converged
      } catch let error as PolicyRefreshError {
        return BrewMDMDaemonPolicyConvergence.refreshAttempt(for: error)
      } catch is CancellationError {
        return .cancelled
      } catch {
        return .terminalFailure(.policyTrustUnavailable)
      }
    }
    guard convergenceOutcome == .converged else {
      await custodian.releaseEstablishedSession()
      return
    }
    try statusStore.recordCheckIn(at: currentUnixSeconds())
    await custodian.releaseEstablishedSession()
    let policyTrustManager = PolicyTrustManager(store: policyStore)
    let enforcementContext = try await policyTrustManager.enforcementContext(authority: authority)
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
    let dependencyEdgeCollector = HomebrewDependencyEdgeCollector(
      runner: MacOSHomebrewProcessRunner(),
      clock: SystemHomebrewInventoryClock()
    )
    customAttributeReporter = CustomAttributeReportClient(
      sessionAcquirer: custodian,
      transport: transport,
      now: { ISO8601DateFormatter().string(from: Date()) }
    )
    dependencyEdgesReporter = HomebrewDependencyEdgesReportClient(
      collect: {
        try await dependencyEdgeCollector.collect(
          inventoryFormulae: await dependencyEdgeBuffer.consume()
        )
      },
      sessionAcquirer: custodian,
      transport: transport
    )
    inventoryReporter = HomebrewInventoryReportClient(
      collect: {
        let snapshot = try await HomebrewInventoryCollectionLoggingBoundary(
          logger: endpointLogger
        ).collect {
          try await inventoryCollector.collect(
            agentVersion: agentVersion,
            catalogueFormulaIdentities: enforcementContext.catalogueFormulaIdentities
          )
        }
        try statusStore.recordInstalledVersions(
          brewMDMDaemonInstalledVersionProjection(snapshot.content.installed) ?? []
        )
        await reportedSignatureLatch.record(snapshot)
        await dependencyEdgeBuffer.record(snapshot)
        return snapshot
      },
      sessionAcquirer: custodian,
      transport: transport
    )
    let deviceFactsCollector = MacOSDeviceFactsCollector()
    deviceFactsReporter = DeviceFactsReportClient(
      collect: { try deviceFactsCollector.collect() },
      sessionAcquirer: custodian,
      transport: transport
    )
  } catch {
    statusStore.update(BrewMDMDaemonStatusSnapshot(state: .failedClosed))
    return
  }
  let inventoryPublisher = HomebrewInventoryPublicationPublisher(
    report: { _ in
      await reportedSignatureLatch.clear()
      _ = try await inventoryReporter.report()
      return await reportedSignatureLatch.consume()
    },
    dependencyEdgesReport: { try await dependencyEdgesReporter.report() },
    customAttributeReport: { try await customAttributeReporter.report() },
    statusStore: statusStore,
    logger: endpointLogger,
    now: currentUnixSeconds
  )
  let inventoryChangeMonitor = HomebrewInventoryChangeMonitor(
    publisher: inventoryPublisher,
    logger: endpointLogger
  )
  await inventoryChangeMonitor.publishStartupInventory()
  let inventoryChangeTask = Task { await inventoryChangeMonitor.run() }
  let deviceFactsTask = Task { await publishDeviceFacts(deviceFactsReporter) }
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
  await HomebrewRemoteOperationComposition(
    agentVersion: agentVersion,
    custodian: custodian,
    bindingStore: bindingStore,
    keyProvider: deviceIdentityKeyProvider,
    policyStore: policyStore,
    inventoryCollector: inventoryCollector,
    statusStore: statusStore,
    inventoryChangeMonitor: inventoryChangeMonitor,
    logger: endpointLogger
  ).run()
  endpointUpdateTask.cancel()
  await endpointUpdateTask.value
  deviceFactsTask.cancel()
  await deviceFactsTask.value
  inventoryChangeTask.cancel()
  await inventoryChangeTask.value
}
withExtendedLifetime(
  (statusListener, statusStore, custodian, catalogueSubmitter, inventoryCollector)
) {
  dispatchMain()
}

private func currentUnixSeconds() -> UInt64 {
  let seconds = Date().timeIntervalSince1970
  return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
}

private func publishDeviceFacts(_ reporter: DeviceFactsReportClient) async {
  while !Task.isCancelled {
    let delay: Duration
    do {
      try await reporter.report()
      delay = .seconds(6 * 60 * 60)
    } catch is CancellationError {
      return
    } catch {
      delay = .seconds(5 * 60)
    }
    do {
      try await Task.sleep(for: delay)
    } catch {
      return
    }
  }
}
