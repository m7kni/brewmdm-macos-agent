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
    package let clientIdentities: BrewMDMCodeSigningIdentitySet
    package let mutationClientIdentity: BrewMDMCodeSigningIdentity
    /// The signed CLI, which the managed `brew` launcher runs to forward a
    /// local user's mutating command (macos-agent #440).
    package let localHomebrewClientIdentity: BrewMDMCodeSigningIdentity
    package let policyRefreshConfiguration: BrewMDMDaemonPolicyRefreshLaunchConfiguration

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
            clientIdentities: BrewMDMCodeSigningIdentitySet(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifiers: [
                    BrewMDMExecutableContract.cliBundleIdentifier,
                    BrewMDMExecutableContract.appBundleIdentifier,
                ]
            ),
            mutationClientIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.appBundleIdentifier
            ),
            localHomebrewClientIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier
            ),
            policyRefreshConfiguration: try BrewMDMDaemonPolicyRefreshLaunchConfiguration.make(
                signingInfo: signingInfo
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
