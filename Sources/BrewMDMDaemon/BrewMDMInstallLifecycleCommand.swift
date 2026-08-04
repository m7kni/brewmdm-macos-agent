package enum BrewMDMInstallLifecycleCommand: Equatable, Sendable {
    case install
    case uninstall

    package static func parse(_ arguments: [String]) -> Self? {
        switch arguments {
        case ["install"]:
            .install
        case ["uninstall"]:
            .uninstall
        default:
            nil
        }
    }
}
