import BrewMDMDaemon
import BrewMDMDeviceIdentity
import BrewMDMXPC
import Darwin
import Dispatch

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
let statusListener = BrewMDMDaemonStatusListener(
    machServiceName: statusConfiguration.machServiceName,
    clientIdentity: statusConfiguration.clientIdentity,
    exportedObject: { _ in BrewMDMDaemonStatusService(provider: statusStore) }
)
let custodian = BrewMDMEnrollmentCustodian(
    configurationReader: DarwinBrewMDMEnrollmentConfigurationReader(),
    keyProvider: DarwinBrewMDMDaemonDeviceIdentityKeyProvider(),
    enrollmentStarter: ProductionBrewMDMEnrollmentStarter(),
    bindingStore: DarwinBrewMDMEnrollmentBindingStore(),
    sessionMinter: ProductionBrewMDMDeviceSessionMinter(),
    statusUpdater: statusStore
)

statusListener.activate()
Task {
    try? await custodian.establishSession()
}
withExtendedLifetime((statusListener, statusStore, custodian)) {
    dispatchMain()
}
