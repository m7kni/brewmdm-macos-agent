package enum BrewMDMDaemonLaunchGateResult: Equatable, Sendable {
    case allowed
    case rootRejected
    case identityRejected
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
