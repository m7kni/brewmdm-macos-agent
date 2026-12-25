import Darwin
import Dispatch
import Foundation
import os
import Synchronization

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
        let stop = ScriptRunnerStopRequest()
        guard let configuration = ScriptRunnerConfiguration.system(shouldStop: { stop.isMade }) else {
            logger.error("service-account-unavailable")
            return EX_CONFIG
        }
        do {
            switch arguments {
            case []:
                // launchd asks first and kills after 30 seconds. In between the script is ended and
                // its result written.
                signal(SIGTERM, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                source.setEventHandler { stop.make() }
                source.activate()
                defer { source.cancel() }
                guard let pass = try ScriptRunnerPass.begin(configuration) else { return EX_TEMPFAIL }
                try await pass.run()
            case ["reload"]:
                let status = ScriptRunnerReload.system().run(in: try ScriptRunnerPass.stateDirectory(configuration))
                if status == EX_SOFTWARE { logger.error("reload-failed: the job may not be loaded") }
                return status
            case ["reset-trust"]:
                guard let pass = try ScriptRunnerPass.begin(configuration, waitingAtMost: nil) else {
                    return EX_SOFTWARE
                }
                print(try pass.resetTrust().message)
            case let words where words.count == 3 && words[0] == ScriptRunnerUserMode.argument:
                return ScriptRunnerUserMode(configuration: configuration).run(runId: words[1], userID: words[2])
            default:
                return EX_USAGE
            }
            return EXIT_SUCCESS
        } catch {
            logger.error("pass-failed")
            if arguments == ["reset-trust"] {
                try? FileHandle.standardError.write(contentsOf: Data("The reset did not finish. Run it again.\n".utf8))
            }
            return EX_SOFTWARE
        }
    }
}

final class ScriptRunnerStopRequest: Sendable {
    private let made = Mutex(false)

    var isMade: Bool { made.withLock { $0 } }

    func make() {
        made.withLock { $0 = true }
    }
}
