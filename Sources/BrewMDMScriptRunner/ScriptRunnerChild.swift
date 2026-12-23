import BrewMDMManagedScript
import Darwin
import Foundation

/// A script's process. It is created suspended, so the runner can write down which process it is
/// before the script does anything.
struct ScriptRunnerChild {
    let processIdentifier: pid_t
    let standardOutputRead: Int32
    let standardErrorRead: Int32

    /// The input is empty unless the caller names an open file.
    static func startSuspended(
        _ command: [String], environment: [String: String], workingDirectory: String, standardInput: Int32? = nil
    ) throws -> ScriptRunnerChild {
        var pipes: [Int32] = [-1, -1, -1, -1]
        var started = false
        defer {
            // The child has its own copies of the ends it writes to.
            for (index, descriptor) in pipes.enumerated() where descriptor >= 0 && (!started || index % 2 == 1) {
                _ = Darwin.close(descriptor)
            }
        }
        for first in [0, 2] {
            var ends: [Int32] = [-1, -1]
            guard Darwin.pipe(&ends) == 0 else { throw ScriptRunnerFileError.unavailable }
            pipes[first] = ends[0]
            pipes[first + 1] = ends[1]
            let flags = fcntl(ends[0], F_GETFL)
            guard flags >= 0, fcntl(ends[0], F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw ScriptRunnerFileError.unavailable
            }
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw ScriptRunnerFileError.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw ScriptRunnerFileError.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(POSIX_SPAWN_START_SUSPENDED) | Int16(POSIX_SPAWN_SETSID)
            | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK)
        // Every descriptor that is not named here is closed in the child.
        guard posix_spawn_file_actions_addchdir(&actions, workingDirectory) == 0,
              (standardInput.map { posix_spawn_file_actions_adddup2(&actions, $0, STDIN_FILENO) }
                  ?? posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[3], STDERR_FILENO) == 0,
              setCleanSignals(&attributes),
              posix_spawnattr_setflags(&attributes, flags) == 0
        else { throw ScriptRunnerFileError.unavailable }

        var child: pid_t = 0
        let variables = environment.map { "\($0.key)=\($0.value)" }.sorted()
        let result = withManagedScriptCStrings(command) { arguments in
            withManagedScriptCStrings(variables) { variables in
                posix_spawn(&child, command[0], &actions, &attributes, arguments, variables)
            }
        }
        guard result == 0 else { throw ScriptRunnerFileError.unavailable }
        started = true
        return ScriptRunnerChild(
            processIdentifier: child, standardOutputRead: pipes[0], standardErrorRead: pipes[2]
        )
    }

    /// This job ignores SIGTERM, and its threads block most signals. A program that it starts must do
    /// neither. Counts only with `POSIX_SPAWN_SETSIGDEF` and `POSIX_SPAWN_SETSIGMASK`.
    static func setCleanSignals(_ attributes: inout posix_spawnattr_t?) -> Bool {
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in 1..<Int32(32) where signal != SIGKILL && signal != SIGSTOP { sigaddset(&defaults, signal) }
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        return posix_spawnattr_setsigdefault(&attributes, &defaults) == 0
            && posix_spawnattr_setsigmask(&attributes, &unblocked) == 0
    }

    func resume() {
        _ = kill(processIdentifier, SIGCONT)
    }

    /// Ends a process that never got to run anything.
    func abandon() {
        _ = kill(processIdentifier, SIGKILL)
        var status: Int32 = 0
        while waitpid(processIdentifier, &status, 0) < 0, errno == EINTR {}
        _ = Darwin.close(standardOutputRead)
        _ = Darwin.close(standardErrorRead)
    }
}
