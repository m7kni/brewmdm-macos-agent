import Darwin
import Dispatch

/// One process for the whole of its life. An identifier alone can be reused.
package struct ManagedScriptProcessIdentifier: Codable, Hashable, Sendable {
    package let processIdentifier: pid_t
    package let startedSeconds: Int
    package let startedMicroseconds: Int32

    fileprivate init(_ process: kinfo_proc) {
        let started = process.kp_proc.p_un.__p_starttime
        processIdentifier = process.kp_proc.p_pid
        startedSeconds = started.tv_sec
        startedMicroseconds = started.tv_usec
    }

    package init(processIdentifier: pid_t, startedSeconds: Int, startedMicroseconds: Int32) {
        self.processIdentifier = processIdentifier
        self.startedSeconds = startedSeconds
        self.startedMicroseconds = startedMicroseconds
    }

    /// The process that has this identifier now, or nil when there is none.
    package static func current(_ identifier: pid_t) -> Self? {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, identifier]
        var process = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, 4, &process, &length, nil, 0) == 0,
              length >= MemoryLayout<kinfo_proc>.stride, process.kp_proc.p_pid == identifier
        else { return nil }
        return Self(process)
    }

    /// Checks the start time again just before the signal, so a reused identifier gets none.
    fileprivate func signal(_ signal: Int32) {
        guard Self.current(processIdentifier) == self else { return }
        _ = kill(processIdentifier, signal)
    }
}

/// The processes a script is responsible for: its session, its process group
/// and every descendant seen while it ran. A process belongs to one of these
/// unless the script made it leave the session, the group and its parent within
/// one observation interval.
package struct ManagedScriptProcessTree {
    /// How long a script has to stop after SIGTERM. A local process guard, not
    /// a protocol bound.
    package static let graceNanoseconds: UInt64 = 5_000_000_000

    package enum Scope: Sendable {
        /// Every process whose real user is this account. A set-user-identifier
        /// program keeps its real user, so it is included unless it changes that
        /// as well, which needs root.
        case ownUser
        /// Every process. For root, whose script can start one as any user.
        case everyUser
    }

    private struct Entry {
        let identity: ManagedScriptProcessIdentifier
        let parent: pid_t
        let group: pid_t
        let session: pid_t
        let isZombie: Bool

        func carries(_ leader: pid_t) -> Bool {
            identity.processIdentifier == leader || group == leader || session == leader
        }
    }

    private let leader: pid_t
    /// An unreaped child keeps its identifier, and so its group and session, to itself.
    private let leaderIsChild: Bool
    private let scope: Scope
    private var members: Set<ManagedScriptProcessIdentifier> = []

    /// For a script that this process started and has not reaped.
    package init(child leader: pid_t, scope: Scope) {
        self.leader = leader
        leaderIsChild = true
        self.scope = scope
    }

    /// For a script that an earlier process started. The caller has just found it alive.
    package init(found leader: ManagedScriptProcessIdentifier, scope: Scope) {
        self.leader = leader.processIdentifier
        leaderIsChild = false
        self.scope = scope
        members = [leader]
    }

    /// The live processes of the script, or nil when the process table could
    /// not be read.
    @discardableResult
    package mutating func observe() -> [ManagedScriptProcessIdentifier]? {
        guard let table = Self.processTable(scope) else { return nil }
        // Without a child to hold it, the number stays the script's own for as long as one known
        // process still carries it.
        let leaderIsHeld = leaderIsChild || table.contains { members.contains($0.identity) && $0.carries(leader) }
        extend(from: table, leaderIsHeld: leaderIsHeld)
        return table.filter { !$0.isZombie && owns($0, leaderIsHeld) }.map(\.identity)
    }

    /// Asks every process of the script to stop, waits for the grace and then kills what is
    /// left. True when nothing of it is alive.
    package mutating func end(whileWaiting wait: () -> Void) -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.graceNanoseconds
        var asked: Set<ManagedScriptProcessIdentifier> = []
        var askedGroup = false
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let alive = observe() {
                if alive.isEmpty { break }
                // Each process is asked once, so a script's own SIGTERM handler
                // runs once. One that starts during the grace is asked as well.
                for process in alive where asked.insert(process).inserted { process.signal(SIGTERM) }
            } else if leaderIsChild, !askedGroup {
                // The process table is unreadable: the group is all that is known.
                askedGroup = true
                _ = kill(-leader, SIGTERM)
            }
            wait()
        }
        return killSurvivors()
    }

    /// Kills until nothing of the script is alive. An unreadable process table
    /// never counts as nothing alive.
    private mutating func killSurvivors() -> Bool {
        for _ in 0..<20 {
            if leaderIsChild {
                _ = kill(-leader, SIGKILL)
                _ = kill(leader, SIGKILL)
            }
            if let alive = observe() {
                if alive.isEmpty { return true }
                for process in alive { process.signal(SIGKILL) }
            }
            usleep(10_000)
        }
        return false
    }

    /// Members are matched by start time as well as identifier, so a reused
    /// identifier is never taken for one.
    private func owns(_ entry: Entry, _ leaderIsHeld: Bool) -> Bool {
        (leaderIsHeld && entry.carries(leader)) || members.contains(entry.identity)
    }

    private mutating func extend(from table: [Entry], leaderIsHeld: Bool) {
        var parents: Set<pid_t> = leaderIsHeld ? [leader] : []
        for entry in table where owns(entry, leaderIsHeld) {
            members.insert(entry.identity)
            parents.insert(entry.identity.processIdentifier)
        }
        var grew = true
        while grew {
            grew = false
            for entry in table where parents.contains(entry.parent) {
                guard members.insert(entry.identity).inserted else { continue }
                parents.insert(entry.identity.processIdentifier)
                grew = true
            }
        }
    }

    private static func processTable(_ scope: Scope) -> [Entry]? {
        for _ in 0..<5 {
            if let table = readProcessTable(scope) { return table }
        }
        return nil
    }

    private static func readProcessTable(_ scope: Scope) -> [Entry]? {
        var name: [Int32] = switch scope {
        case .ownUser: [CTL_KERN, KERN_PROC, KERN_PROC_RUID, Int32(bitPattern: getuid())]
        case .everyUser: [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        }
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
            Entry(
                identity: ManagedScriptProcessIdentifier(process),
                parent: process.kp_eproc.e_ppid,
                group: process.kp_eproc.e_pgid,
                session: getsid(process.kp_proc.p_pid),
                isZombie: Int32(process.kp_proc.p_stat) == SZOMB
            )
        }
    }
}
