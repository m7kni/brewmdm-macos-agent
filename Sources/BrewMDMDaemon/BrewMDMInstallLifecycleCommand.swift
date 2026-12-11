package enum BrewMDMInstallLifecycleCommand: Equatable, Sendable {
    case install
    case uninstall
    case prepareHomebrew

    package static func parse(_ arguments: [String]) -> Self? {
        switch arguments {
        case ["install"]:
            .install
        case ["uninstall"]:
            .uninstall
        case ["prepare-homebrew"]:
            .prepareHomebrew
        default:
            nil
        }
    }

    package var logValue: String {
        switch self {
        case .install: "install"
        case .uninstall: "uninstall"
        case .prepareHomebrew: "prepare-homebrew"
        }
    }
}

package enum BrewMDMInstallLifecycleFailureLog {
    // A stage name alone is not a diagnosis, and on a rollback stage it names
    // the wrong subsystem: a failed install reports stage=service-account-removal
    // whether the account system failed or the ownership migration did and the
    // account removal is merely its rollback. Recording the error alongside the
    // stage is what separates those two without a source read.
    //
    // The error's type and its case are recorded, never a value. Every error on
    // this path is a payload-free enum or a POSIX errno, so neither carries
    // caller data, and the log line is emitted as public.
    package static func message(
        command: BrewMDMInstallLifecycleCommand?,
        stage: BrewMDMInstallLifecycleStage,
        error: Error? = nil,
        rollbackError: Error? = nil
    ) -> String {
        var message = "event=install-lifecycle-failed command=\(command?.logValue ?? "unknown") stage=\(stage.rawValue)"
        if let error {
            message += " error-type=\(String(describing: type(of: error))) error=\(String(describing: error))"
        }
        // A rollback that fails must never be the only thing reported. The
        // originating failure stays the headline; the rollback is additional.
        if let rollbackError {
            message += " rollback-error-type=\(String(describing: type(of: rollbackError)))"
            message += " rollback-error=\(String(describing: rollbackError))"
        }
        return message
    }
}

package enum BrewMDMInstallLifecycleConsoleMessage {
    package static func success(command: BrewMDMInstallLifecycleCommand) -> String {
        switch command {
        case .install:
            "BrewMDM install completed."
        case .uninstall:
            "BrewMDM uninstall completed; no managed install state remains."
        case .prepareHomebrew:
            "BrewMDM Homebrew preparation completed. No agent services or Homebrew were installed."
        }
    }
}
