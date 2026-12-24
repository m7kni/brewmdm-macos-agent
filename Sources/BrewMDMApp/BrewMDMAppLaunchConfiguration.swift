import BrewMDMXPC

enum BrewMDMAppLaunchError: Error, Equatable, Sendable {
    case unexpectedSelfIdentifier
}

struct BrewMDMAppLaunchConfiguration: Sendable {
    let machServiceName: BrewMDMDaemonStatusMachServiceName
    let daemonIdentity: BrewMDMCodeSigningIdentity
    let appIdentity: BrewMDMCodeSigningIdentity

    static func make(signingInfo: any BrewMDMSelfSigningInfoProviding) throws -> Self {
        let selfIdentity = try signingInfo.selfSigningInfo()
        guard selfIdentity.bundleIdentifier == BrewMDMExecutableContract.appBundleIdentifier else {
            throw BrewMDMAppLaunchError.unexpectedSelfIdentifier
        }
        return try Self(
            machServiceName: BrewMDMDaemonStatusMachServiceName(
                BrewMDMDaemonStatusContract.machServiceName
            ),
            daemonIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.daemonBundleIdentifier
            ),
            appIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: selfIdentity.bundleIdentifier
            )
        )
    }
}
