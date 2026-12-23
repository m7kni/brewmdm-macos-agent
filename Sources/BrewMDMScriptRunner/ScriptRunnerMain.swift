import Darwin
import Foundation
import os

/// Runs approved admin scripts as root. launchd starts it; it has no service, socket or other
/// way in for a local caller, and it takes no work from its arguments.
@main
enum ScriptRunnerMain {
    private static let logger = Logger(subsystem: "app.brewmdm", category: "script-runner")

    static func main() async {
        exit(await run(Array(CommandLine.arguments.dropFirst())))
    }

    static func run(_ arguments: [String]) async -> Int32 {
        guard getuid() == 0, geteuid() == 0 else { return EX_NOPERM }
        umask(0o022)
        guard let configuration = ScriptRunnerConfiguration.system() else {
            logger.error("service-account-unavailable")
            return EX_CONFIG
        }
        do {
            switch arguments {
            case []:
                guard let pass = try ScriptRunnerPass.begin(configuration) else { return EX_TEMPFAIL }
                try await pass.run()
            case ["reload"]:
                return ScriptRunnerReload.system().run(in: try ScriptRunnerPass.stateDirectory(configuration))
            case ["reset-trust"]:
                guard let pass = try ScriptRunnerPass.begin(configuration, waitingAtMost: nil) else {
                    return EX_SOFTWARE
                }
                try pass.resetTrust()
            default:
                return EX_USAGE
            }
            return EXIT_SUCCESS
        } catch {
            logger.error("pass-failed")
            return EX_SOFTWARE
        }
    }
}
