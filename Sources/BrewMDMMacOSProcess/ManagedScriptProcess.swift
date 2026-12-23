import BrewMDMInventoryCollector
import BrewMDMManagedScript
import Darwin
import Dispatch
import Foundation
import os

struct ManagedScriptLaunch: Sendable {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
    let workingDirectory: String
    let serviceAccount: ManagedScriptServiceAccount
}

/// What one launched run may use: its per-stream output bound and its timeout.
struct ManagedScriptRunBounds: Sendable {
    let outputBytes: Int
    let timeoutMilliseconds: UInt64
}

struct ManagedScriptExecution: Sendable {
    let outcome: ManagedScriptOutcome
    let standardOutput: ManagedScriptOutput
    let standardError: ManagedScriptOutput
    let durationMilliseconds: UInt64
}

/// Runs one script child to its end. The run ends when the script itself
/// exits, not when every holder of its pipes does, and whatever it left running
/// is ended before the result is returned.
enum ManagedScriptProcess {
    /// How long a timed-out or cancelled script has to stop after SIGTERM.
    static let terminationGraceNanoseconds = ManagedScriptProcessTree.graceNanoseconds

    static func run(_ launch: ManagedScriptLaunch, bounds: ManagedScriptRunBounds) async -> ManagedScriptExecution {
        let worker = Task.detached(executorPreference: BlockingWaitExecutor.shared) {
            Self.runSynchronously(launch, bounds: bounds)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func runSynchronously(
        _ launch: ManagedScriptLaunch,
        bounds: ManagedScriptRunBounds
    ) -> ManagedScriptExecution {
        guard !Task.isCancelled else { return unlaunched(.cancelled) }
        // The detached worker checks its actual credentials before spawning.
        let identity = ManagedScriptProcessIdentity.current()
        guard !identity.hasRootUser else { return unlaunched(.refused(.runningAsRoot)) }
        guard identity.matches(launch.serviceAccount) else { return unlaunched(.refused(.contextUnavailable)) }
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline: HomebrewProcessDeadline
        let spawned: HomebrewSpawnedProcess
        do {
            deadline = try HomebrewProcessDeadline(
                startNanoseconds: started,
                timeout: .milliseconds(Int64(clamping: bounds.timeoutMilliseconds))
            )
            spawned = try spawn(launch)
        } catch {
            return unlaunched(.refused(.launchFailed))
        }
        var run = ManagedScriptProcessRun(
            leader: spawned.processIdentifier, standardOutputRead: spawned.stdoutRead,
            standardErrorRead: spawned.stderrRead, outputBytes: bounds.outputBytes, scope: .ownUser
        )
        let end = run.waitForEnd(
            hasExpired: { deadline.hasExpired(nowNanoseconds: $0) }, shouldStop: { Task.isCancelled }
        )
        let duration = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let (waitStatus, nothingLeft) = run.endEverything()
        if !nothingLeft {
            Logger(subsystem: "app.brewmdm", category: "containment").error("managed-script-processes-remain")
        }
        return ManagedScriptExecution(
            outcome: outcome(of: end, waitStatus: waitStatus),
            standardOutput: run.standardOutput.finish(),
            standardError: run.standardError.finish(),
            durationMilliseconds: duration
        )
    }

    private static func outcome(of end: ManagedScriptProcessEnd, waitStatus: Int32?) -> ManagedScriptOutcome {
        switch end {
        case .timedOut: return .timedOut
        case .stopped: return .cancelled
        case .outputUnavailable: return .outputUnavailable
        case .exited:
            guard let waitStatus else { return .outputUnavailable }
            let signal = waitStatus & 0x7f
            return signal == 0
                ? .exited(status: (waitStatus >> 8) & 0xff)
                : .signalled(signal: signal)
        }
    }

    private static func unlaunched(_ outcome: ManagedScriptOutcome) -> ManagedScriptExecution {
        ManagedScriptExecution(
            outcome: outcome, standardOutput: .empty, standardError: .empty, durationMilliseconds: 0
        )
    }

    private static func spawn(_ launch: ManagedScriptLaunch) throws -> HomebrewSpawnedProcess {
        var descriptors = try HomebrewPipeDescriptors.open()
        defer { descriptors.closeAll() }
        guard setNonBlocking(descriptors.stdoutRead), setNonBlocking(descriptors.stderrRead) else {
            throw MacOSHomebrewProcessError.launchFailed
        }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        // POSIX_SPAWN_CLOEXEC_DEFAULT closes every descriptor not named here.
        guard posix_spawn_file_actions_addchdir(&fileActions, launch.workingDirectory) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, descriptors.stdoutWrite, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, descriptors.stderrWrite, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0
        else { throw MacOSHomebrewProcessError.launchFailed }

        var processIdentifier: pid_t = 0
        let environment = launch.environment.map { "\($0.key)=\($0.value)" }.sorted()
        let spawnResult: Int32 = try HomebrewSpawnAttributes.withConfigured { attributes in
            // The child inherits the spawning thread's signal mask, and a worker
            // thread blocks most signals, so without an empty mask SIGTERM would
            // never reach the script. A signal the daemon ignores would be ignored
            // by the script too.
            var defaults = sigset_t()
            sigemptyset(&defaults)
            for signal in [SIGHUP, SIGINT, SIGTERM, SIGPIPE, SIGCHLD] { sigaddset(&defaults, signal) }
            var unblocked = sigset_t()
            sigemptyset(&unblocked)
            // A new session, so a job the script moves to its own process group
            // still belongs to it. This replaces the process-group flag: a session
            // leader is already the leader of a group of its own.
            let flags = Int16(POSIX_SPAWN_SETSID) | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
                | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK)
            guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
                  posix_spawnattr_setsigmask(&attributes, &unblocked) == 0,
                  posix_spawnattr_setflags(&attributes, flags) == 0
            else { return EINVAL }
            return withManagedScriptCStrings([launch.executablePath] + launch.arguments) { arguments in
                withManagedScriptCStrings(environment) { variables in
                    posix_spawn(
                        &processIdentifier, launch.executablePath, &fileActions, &attributes,
                        arguments, variables
                    )
                }
            }
        }
        guard spawnResult == 0 else { throw MacOSHomebrewProcessError.launchFailed }
        let spawned = HomebrewSpawnedProcess(
            processIdentifier: processIdentifier,
            stdoutRead: descriptors.stdoutRead,
            stderrRead: descriptors.stderrRead
        )
        descriptors.stdoutRead = -1
        descriptors.stderrRead = -1
        return spawned
    }

    private static func setNonBlocking(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
    }
}
