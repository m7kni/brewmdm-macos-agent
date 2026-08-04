import BrewMDMXPC

package enum BrewMDMDaemonLaunchGateResult: Equatable, Sendable {
    case allowed
    case rootRejected
    case identityRejected
}

package enum BrewMDMDaemonStatusLaunchError: Error, Equatable, Sendable {
    case unexpectedSelfIdentifier
}

package struct BrewMDMDaemonStatusLaunchConfiguration: Sendable {
    package let machServiceName: BrewMDMDaemonStatusMachServiceName
    package let clientIdentity: BrewMDMCodeSigningIdentity

    package static func make(
        signingInfo: any BrewMDMSelfSigningInfoProviding
    ) throws -> Self {
        let selfIdentity = try signingInfo.selfSigningInfo()
        guard selfIdentity.bundleIdentifier == BrewMDMExecutableContract.daemonBundleIdentifier
        else {
            throw BrewMDMDaemonStatusLaunchError.unexpectedSelfIdentifier
        }
        return try Self(
            machServiceName: BrewMDMDaemonStatusMachServiceName(
                BrewMDMDaemonStatusContract.machServiceName
            ),
            clientIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier
            )
        )
    }
}

package enum BrewMDMDaemonLaunchGate {
    private static let serviceAccount = "brewmdm"

    package static func validate(
        effectiveUserID: UInt32,
        accountName: String
    ) -> BrewMDMDaemonLaunchGateResult {
        guard effectiveUserID != 0 else { return .rootRejected }
        guard accountName == serviceAccount else { return .identityRejected }
        return .allowed
    }
}
