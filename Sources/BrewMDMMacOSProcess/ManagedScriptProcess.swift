import Darwin
import Dispatch
import Foundation

struct ManagedScriptLaunch: Sendable {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
    let workingDirectory: String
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

    static func run(_ launch: ManagedScriptLaunch, limits: ManagedScriptLimits) async -> ManagedScriptExecution {
        let worker = Task.detached { Self.runSynchronously(launch, limits: limits) }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func runSynchronously(
        _ launch: ManagedScriptLaunch,
        limits: ManagedScriptLimits
    ) -> ManagedScriptExecution {
        guard !Task.isCancelled else { return unlaunched(.cancelled) }
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline: HomebrewProcessDeadline
        let spawned: HomebrewSpawnedProcess
        do {
            deadline = try HomebrewProcessDeadline(
                startNanoseconds: started,
                timeout: .seconds(Int64(clamping: limits.timeoutSeconds))
            )
            spawned = try spawn(launch)
        } catch {
            return unlaunched(.refused(.launchFailed))
        }
        var run = ManagedScriptProcessRun(spawned: spawned, outputBytes: limits.outputBytes)
        let outcome = run.waitForEnd(deadline: deadline)
        let duration = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        run.endEverything()
        return ManagedScriptExecution(
            outcome: outcome,
            standardOutput: run.standardOutput.finish(),
            standardError: run.standardError.finish(),
            durationMilliseconds: duration
        )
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
            // A signal the daemon ignores would otherwise be ignored by the script.
            var defaults = sigset_t()
            sigemptyset(&defaults)
            for signal in [SIGHUP, SIGINT, SIGTERM, SIGPIPE, SIGCHLD] { sigaddset(&defaults, signal) }
            let flags = Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
                | Int16(POSIX_SPAWN_SETSIGDEF)
            guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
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

private struct ManagedScriptProcessRun {
    /// Enough reads to empty a full pipe once the script has exited, and no
    /// more, so a process it left writing cannot hold the run open.
    private static let finalReads = 16
    private static let readBytes = 16 * 1024
    private static let treeIntervalNanoseconds: UInt64 = 100_000_000

    private let leader: pid_t
    private var leaderReaped = false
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

    mutating func waitForEnd(deadline: HomebrewProcessDeadline) -> ManagedScriptOutcome {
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
            if let status = reapLeader() {
                drainBoth(reads: Self.finalReads)
                if readFailed { return .outputUnavailable }
                let signal = status & 0x7f
                return signal == 0
                    ? .exited(status: (status >> 8) & 0xff)
                    : .signalled(signal: signal)
            }
            if deadline.hasExpired(nowNanoseconds: now) { return .timedOut }
            waitForOutput()
        }
    }

    /// Ends the script, its process group and every descendant seen while it
    /// ran, and closes the pipes. Safe whatever state the run ended in.
    mutating func endEverything() {
        if !leaderReaped { tree.observe() }
        signalGroup(SIGTERM)
        let graceDeadline = DispatchTime.now().uptimeNanoseconds
            + ManagedScriptProcess.terminationGraceNanoseconds
        while DispatchTime.now().uptimeNanoseconds < graceDeadline {
            discardOutput()
            _ = reapLeader()
            if leaderReaped, !groupExists { break }
            waitForOutput()
        }
        if !leaderReaped || groupExists { signalGroup(SIGKILL) }
        if !leaderReaped {
            var status: Int32 = 0
            while waitpid(leader, &status, 0) < 0, errno == EINTR {}
            leaderReaped = true
        }
        tree.killSurvivors()
        Self.close(&standardOutputRead)
        Self.close(&standardErrorRead)
    }

    private var groupExists: Bool {
        errno = 0
        return kill(-leader, 0) == 0 || errno == EPERM
    }

    /// The leader is signalled by its own identifier too, because a script can
    /// move itself to another process group. Once reaped it is never signalled.
    private func signalGroup(_ signal: Int32) {
        _ = kill(-leader, signal)
        if !leaderReaped { _ = kill(leader, signal) }
    }

    private mutating func reapLeader() -> Int32? {
        guard !leaderReaped else { return nil }
        var status: Int32 = 0
        while true {
            let result = waitpid(leader, &status, WNOHANG)
            if result == leader {
                leaderReaped = true
                return status
            }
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

/// The descendants of a script, found by parentage while it runs. A job the
/// script moved to its own process group escapes a group signal; this still
/// ends it. A process that was started and orphaned between two observations
/// is outside it.
struct ManagedScriptProcessTree {
    private struct Member: Hashable {
        let processIdentifier: pid_t
        let startedSeconds: Int
        let startedMicroseconds: Int32
    }

    private struct Entry {
        let member: Member
        let parent: pid_t
    }

    private let leader: pid_t
    private var members: Set<Member> = []

    init(leader: pid_t) {
        self.leader = leader
    }

    /// Call only while the leader is unreaped, so its identifier is still its own.
    mutating func observe() {
        extend(from: Self.processTable(), roots: [leader])
    }

    /// Members are matched by start time as well as identifier, so a reused
    /// identifier is never signalled.
    mutating func killSurvivors() {
        for _ in 0..<3 {
            let table = Self.processTable()
            extend(from: table, roots: [])
            let alive = table.map(\.member).filter { members.contains($0) }
            if alive.isEmpty { return }
            for member in alive { _ = kill(member.processIdentifier, SIGKILL) }
            usleep(10_000)
        }
    }

    private mutating func extend(from table: [Entry], roots: Set<pid_t>) {
        var parents = roots
        for entry in table where members.contains(entry.member) {
            parents.insert(entry.member.processIdentifier)
        }
        var grew = true
        while grew {
            grew = false
            for entry in table where parents.contains(entry.parent) {
                guard entry.member.processIdentifier != leader,
                      members.insert(entry.member).inserted
                else { continue }
                parents.insert(entry.member.processIdentifier)
                grew = true
            }
        }
    }

    /// Every process of this account. Descendants cannot change account,
    /// because the account is not root.
    private static func processTable() -> [Entry] {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: geteuid())]
        let nameCount = u_int(name.count)
        var length = 0
        guard sysctl(&name, nameCount, nil, &length, nil, 0) == 0, length > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        // Room for processes that start between the two calls.
        let capacity = length / stride + 64
        var table = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        length = capacity * stride
        guard sysctl(&name, nameCount, &table, &length, nil, 0) == 0 else { return [] }
        return table.prefix(length / stride).map { process in
            let started = process.kp_proc.p_un.__p_starttime
            return Entry(
                member: Member(
                    processIdentifier: process.kp_proc.p_pid,
                    startedSeconds: started.tv_sec,
                    startedMicroseconds: started.tv_usec
                ),
                parent: process.kp_eproc.e_ppid
            )
        }
    }
}
