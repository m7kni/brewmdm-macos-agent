import BrewMDMBuild
import BrewMDMManagedScript
import Darwin
import Foundation

/// Starts the job again after an agent update, without cutting off a script. It holds the job's
/// own lock throughout, so no script can begin while launchd lets the old job go.
struct ScriptRunnerReload: Sendable {
    let label: String
    let propertyListPath: String
    /// Runs launchctl with these arguments and returns its exit status, or nil when it did not
    /// end before the given uptime.
    let launchctl: @Sendable ([String], UInt64) -> Int32?
    /// For the stop, and again for the start.
    var limitNanoseconds: UInt64 = 60_000_000_000

    static func system() -> ScriptRunnerReload {
        let label = "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).scripts"
        return ScriptRunnerReload(
            label: label,
            propertyListPath: "/Library/LaunchDaemons/\(label).plist",
            launchctl: { ScriptRunnerCommand.run("/bin/launchctl", arguments: $0, until: $1) }
        )
    }

    /// `EX_TEMPFAIL` when a script is running. The job is then left alone, and the new program
    /// starts with its next start.
    func run(in directory: ScriptRunnerDirectory) -> Int32 {
        guard let lock = ScriptRunnerLock.acquire(in: directory, waitingAtMost: 0) else { return EX_TEMPFAIL }
        return withExtendedLifetime(lock) { restart() }
    }

    private func restart() -> Int32 {
        let stopped = DispatchTime.now().uptimeNanoseconds + limitNanoseconds
        // A timed-out print tells us nothing about the job. Do not launch a
        // bootout that we would immediately have to kill.
        if isLoaded(until: stopped), DispatchTime.now().uptimeNanoseconds < stopped {
            _ = launchctl(["bootout", "system/\(label)"], stopped)
            while DispatchTime.now().uptimeNanoseconds < stopped, isLoaded(until: stopped) { usleep(100_000) }
        }
        // The job may be gone by now or go soon, so the start is always tried and has its own time.
        // launchd can refuse a label for a moment after it let the job go.
        let started = DispatchTime.now().uptimeNanoseconds + limitNanoseconds
        repeat {
            if launchctl(["bootstrap", "system", propertyListPath], started) == 0 { return EXIT_SUCCESS }
            usleep(100_000)
        } while DispatchTime.now().uptimeNanoseconds < started
        return EX_SOFTWARE
    }

    /// An answer that did not come counts as loaded, so the wait goes on until the deadline.
    private func isLoaded(until deadline: UInt64) -> Bool {
        launchctl(["print", "system/\(label)"], deadline).map { $0 == 0 } ?? true
    }
}

/// Runs one fixed system tool with no input, no output and a closed environment.
enum ScriptRunnerCommand {
    static func run(_ path: String, arguments: [String], until deadline: UInt64) -> Int32? {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0
        else { return nil }
        var child: pid_t = 0
        let spawned = withManagedScriptCStrings([path] + arguments) { argumentPointers in
            withManagedScriptCStrings(["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]) { environmentPointers in
                posix_spawn(&child, path, &actions, &attributes, argumentPointers, environmentPointers)
            }
        }
        guard spawned == 0 else { return nil }
        var status: Int32 = 0
        while true {
            let ended = waitpid(child, &status, WNOHANG)
            if ended == child { break }
            if ended < 0, errno != EINTR { return nil }
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                // Still this process's own child, so the number cannot name another process.
                _ = kill(child, SIGKILL)
                while waitpid(child, &status, 0) < 0, errno == EINTR {}
                return nil
            }
            usleep(20_000)
        }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}
