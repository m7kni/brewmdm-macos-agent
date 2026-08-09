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

    package var logValue: String {
        switch self {
        case .install: "install"
        case .uninstall: "uninstall"
        }
    }
}

package enum BrewMDMInstallLifecycleFailureLog {
    package static func message(
        command: BrewMDMInstallLifecycleCommand?,
        stage: BrewMDMInstallLifecycleStage
    ) -> String {
        "event=install-lifecycle-failed command=\(command?.logValue ?? "unknown") stage=\(stage.rawValue)"
    }
}
