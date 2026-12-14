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
    /// How long a timed-out or cancelled script has to stop after SIGTERM. A
    /// local process guard, not a protocol bound.
    static let terminationGraceNanoseconds: UInt64 = 5_000_000_000

    static func run(_ launch: ManagedScriptLaunch, bounds: ManagedScriptRunBounds) async -> ManagedScriptExecution {
        let worker = Task.detached { Self.runSynchronously(launch, bounds: bounds) }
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
        var run = ManagedScriptProcessRun(spawned: spawned, outputBytes: bounds.outputBytes)
        let end = run.waitForEnd(deadline: deadline)
        let duration = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let waitStatus = run.endEverything()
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
        case .cancelled: return .cancelled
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
            return withCStrings([launch.executablePath] + launch.arguments) { arguments in
                withCStrings(environment) { variables in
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

    private static func withCStrings<Result>(
        _ strings: [String],
        body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Result
    ) -> Result {
        let pointers = strings.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        var terminated = pointers + [nil]
        return terminated.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }
}

private enum ManagedScriptProcessEnd {
    case exited
    case timedOut
    case cancelled
    case outputUnavailable
}

/// The script is reaped last, after everything it started has been ended. Until
/// then its identifier, and the group and session named after it, stay its own.
private struct ManagedScriptProcessRun {
    /// Enough reads to empty a full pipe once the script has exited, and no
    /// more, so a process it left writing cannot hold the run open.
    private static let finalReads = 16
    private static let readBytes = 16 * 1024
    private static let treeIntervalNanoseconds: UInt64 = 100_000_000

    private let leader: pid_t
    private var standardOutputRead: Int32
    private var standardErrorRead: Int32
    private var readFailed = false
    private var tree: ManagedScriptProcessTree
    private(set) var standardOutput: ManagedScriptOutputCapture
    private(set) var standardError: ManagedScriptOutputCapture

    init(spawned: HomebrewSpawnedProcess, outputBytes: Int) {
        leader = spawned.processIdentifier
        standardOutputRead = spawned.stdoutRead
        standardErrorRead = spawned.stderrRead
        tree = ManagedScriptProcessTree(leader: spawned.processIdentifier)
        standardOutput = ManagedScriptOutputCapture(limit: outputBytes)
        standardError = ManagedScriptOutputCapture(limit: outputBytes)
    }

    mutating func waitForEnd(deadline: HomebrewProcessDeadline) -> ManagedScriptProcessEnd {
        var nextObservation: UInt64 = 0
        while true {
            if Task.isCancelled { return .cancelled }
            drainBoth(reads: 1)
            if readFailed { return .outputUnavailable }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= nextObservation {
                tree.observe()
                nextObservation = now + Self.treeIntervalNanoseconds
            }
            if leaderHasExited {
                drainBoth(reads: Self.finalReads)
                return readFailed ? .outputUnavailable : .exited
            }
            if deadline.hasExpired(nowNanoseconds: now) { return .timedOut }
            waitForOutput()
        }
    }

    /// Ends the script and everything it left running, closes the pipes and
    /// returns the script's wait status.
    mutating func endEverything() -> Int32? {
        let graceDeadline = DispatchTime.now().uptimeNanoseconds
            + ManagedScriptProcess.terminationGraceNanoseconds
        var signalled: Set<pid_t> = []
        while DispatchTime.now().uptimeNanoseconds < graceDeadline {
            discardOutput()
            if let alive = tree.observe() {
                if alive.isEmpty { break }
                // Each process is asked once, so a script's own SIGTERM handler
                // runs once. One that starts during the grace is asked as well.
                for process in alive where signalled.insert(process).inserted { _ = kill(process, SIGTERM) }
            } else if signalled.insert(leader).inserted {
                // The process table is unreadable: the group is all that is known.
                _ = kill(-leader, SIGTERM)
            }
            waitForOutput()
        }
        tree.killSurvivors()
        Self.close(&standardOutputRead)
        Self.close(&standardErrorRead)
        return reapLeader()
    }

    /// True once the script has exited. It is left unreaped.
    private var leaderHasExited: Bool {
        while true {
            var information = siginfo_t()
            let result = waitid(P_PID, id_t(leader), &information, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 { return information.si_pid == leader }
            // Not this process's child any more: there is nothing left to wait for.
            if errno != EINTR { return true }
        }
    }

    private func reapLeader() -> Int32? {
        var status: Int32 = 0
        while true {
            let result = waitpid(leader, &status, 0)
            if result == leader { return status }
            if result < 0, errno == EINTR { continue }
            return nil
        }
    }

    private mutating func drainBoth(reads: Int) {
        Self.drain(&standardOutputRead, reads: reads, failed: &readFailed, into: &standardOutput)
        Self.drain(&standardErrorRead, reads: reads, failed: &readFailed, into: &standardError)
    }

    private mutating func discardOutput() {
        var ignored = false
        var discarded = ManagedScriptOutputCapture(limit: 0)
        Self.drain(&standardOutputRead, reads: Self.finalReads, failed: &ignored, into: &discarded)
        Self.drain(&standardErrorRead, reads: Self.finalReads, failed: &ignored, into: &discarded)
    }

    private static func drain(
        _ descriptor: inout Int32,
        reads: Int,
        failed: inout Bool,
        into capture: inout ManagedScriptOutputCapture
    ) {
        var remaining = reads
        var buffer = [UInt8](repeating: 0, count: readBytes)
        defer { buffer.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, $0.count) } }
        while descriptor >= 0, remaining > 0 {
            let source = descriptor
            let count = buffer.withUnsafeMutableBytes { Darwin.read(source, $0.baseAddress, $0.count) }
            if count > 0 {
                remaining -= 1
                buffer.withUnsafeBytes { capture.append(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            } else if count == 0 {
                capture.markEndOfStream()
                Self.close(&descriptor)
            } else if errno != EINTR {
                if errno != EAGAIN, errno != EWOULDBLOCK { failed = true }
                return
            }
        }
    }

    private func waitForOutput() {
        var descriptors = [standardOutputRead, standardErrorRead]
            .filter { $0 >= 0 }
            .map { pollfd(fd: $0, events: Int16(POLLIN | POLLHUP), revents: 0) }
        guard !descriptors.isEmpty else {
            usleep(10_000)
            return
        }
        _ = descriptors.withUnsafeMutableBufferPointer {
            Darwin.poll($0.baseAddress, nfds_t($0.count), 20)
        }
    }

    private static func close(_ descriptor: inout Int32) {
        guard descriptor >= 0 else { return }
        _ = Darwin.close(descriptor)
        descriptor = -1
    }
}

/// The processes a script is responsible for: its session, its process group
/// and every descendant seen while it ran. A process belongs to one of these
/// unless the script made it leave the session, the group and its parent within
/// one observation interval.
struct ManagedScriptProcessTree {
    private struct Member: Hashable {
        let processIdentifier: pid_t
        let startedSeconds: Int
        let startedMicroseconds: Int32
    }

    private struct Entry {
        let member: Member
        let parent: pid_t
        let group: pid_t
        let session: pid_t
        let isZombie: Bool
    }

    private let leader: pid_t
    private var members: Set<Member> = []

    init(leader: pid_t) {
        self.leader = leader
    }

    /// The live processes of the script, or nil when the process table could
    /// not be read. Call only while the leader is unreaped, so its identifier
    /// still names its own group and session.
    @discardableResult
    mutating func observe() -> [pid_t]? {
        guard let table = Self.processTable() else { return nil }
        extend(from: table)
        return table.filter { !$0.isZombie && owns($0) }.map(\.member.processIdentifier)
    }

    /// Kills until nothing of the script is alive. An unreadable process table
    /// never counts as nothing alive.
    mutating func killSurvivors() {
        for _ in 0..<20 {
            _ = kill(-leader, SIGKILL)
            _ = kill(leader, SIGKILL)
            if let alive = observe() {
                if alive.isEmpty { return }
                for process in alive { _ = kill(process, SIGKILL) }
            }
            usleep(10_000)
        }
        Logger(subsystem: "app.brewmdm", category: "containment").error("managed-script-processes-remain")
    }

    /// Members are matched by start time as well as identifier, so a reused
    /// identifier is never taken for one.
    private func owns(_ entry: Entry) -> Bool {
        entry.member.processIdentifier == leader || entry.group == leader || entry.session == leader
            || members.contains(entry.member)
    }

    private mutating func extend(from table: [Entry]) {
        var parents: Set<pid_t> = [leader]
        for entry in table where owns(entry) { parents.insert(entry.member.processIdentifier) }
        var grew = true
        while grew {
            grew = false
            for entry in table where parents.contains(entry.parent) {
                guard members.insert(entry.member).inserted else { continue }
                parents.insert(entry.member.processIdentifier)
                grew = true
            }
        }
    }

    /// Every process whose real user is this account, or nil when the table
    /// cannot be read. A set-user-identifier program keeps its real user, so it
    /// is included unless it changes that as well, which needs root.
    private static func processTable() -> [Entry]? {
        for _ in 0..<5 {
            if let table = readProcessTable() { return table }
        }
        return nil
    }

    private static func readProcessTable() -> [Entry]? {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_RUID, Int32(bitPattern: getuid())]
        let nameCount = u_int(name.count)
        var length = 0
        // This process is in the table, so an empty one is a failed read.
        guard sysctl(&name, nameCount, nil, &length, nil, 0) == 0, length > 0 else { return nil }
        let stride = MemoryLayout<kinfo_proc>.stride
        // Room for processes that start between the two calls.
        let capacity = length / stride + 64
        var table = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        length = capacity * stride
        guard sysctl(&name, nameCount, &table, &length, nil, 0) == 0, length >= stride else { return nil }
        return table.prefix(length / stride).map { process in
            let started = process.kp_proc.p_un.__p_starttime
            let identifier = process.kp_proc.p_pid
            return Entry(
                member: Member(
                    processIdentifier: identifier,
                    startedSeconds: started.tv_sec,
                    startedMicroseconds: started.tv_usec
                ),
                parent: process.kp_eproc.e_ppid,
                group: process.kp_eproc.e_pgid,
                session: getsid(identifier),
                isZombie: Int32(process.kp_proc.p_stat) == SZOMB
            )
        }
    }
}
