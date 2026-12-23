import BrewMDMManagedScript
import Darwin
import Foundation
import SystemConfiguration

/// The person whose session is on the screen.
struct ScriptRunnerUser: Equatable, Sendable {
    /// macOS keeps lower numbers for its own accounts, such as the one Setup Assistant uses.
    static let lowestUserID: uid_t = 500

    let userID: uid_t
    let groupID: gid_t
    let name: String
    let home: String

    var owner: ScriptRunnerOwner { ScriptRunnerOwner(userID: userID, groupID: groupID) }

    /// Nil at the login window and in Setup Assistant. A locked screen still belongs to someone.
    static func onScreen() -> ScriptRunnerUser? {
        var userID: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &userID, nil) as String?, name != "loginwindow" else {
            return nil
        }
        return account(userID)
    }

    static func account(_ userID: uid_t) -> ScriptRunnerUser? {
        guard userID >= lowestUserID, let user = getpwuid(userID), user.pointee.pw_uid == userID,
              user.pointee.pw_gid != 0
        else { return nil }
        return ScriptRunnerUser(
            userID: userID, groupID: user.pointee.pw_gid,
            name: String(cString: user.pointee.pw_name), home: String(cString: user.pointee.pw_dir)
        )
    }
}

/// What the runner hands to its second half, which starts a script as the signed-in user. It goes
/// through a file that only root can open, because everyone can read a command line.
struct ScriptRunnerUserStart: Codable, Equatable, Sendable {
    /// A local guard, not a protocol bound.
    static let maximumBytes = 1024 * 1024

    let interpreter: String
    let environment: [String: String]
}

/// The second half. It begins as root inside the user's session, gives root up for good and
/// becomes the script's interpreter.
struct ScriptRunnerUserMode: Sendable {
    static let argument = "as-user"

    let configuration: ScriptRunnerConfiguration

    /// `launchctl asuser` joins the user's session. It changes neither the user nor the environment.
    static func command(userID: uid_t, runId: String) -> [String] {
        [
            "/bin/launchctl", "asuser", String(userID),
            "/Library/Application Support/BrewMDM/brewmdm-script-runner", argument, runId, String(userID),
        ]
    }

    /// Returns only when the script could not start. The mark, not the status, tells the runner so,
    /// because a script can end with any status.
    func run(runId: String, userID: String) -> Int32 {
        guard UUID(uuidString: runId)?.uuidString.lowercased() == runId,
              let user = uid_t(userID).flatMap({ ScriptRunnerUser.account($0) }),
              let start = try? Self.readStart(from: STDIN_FILENO, owner: configuration.root),
              let interpreter = ScriptRunnerInterpreter.find(
                  start.interpreter, shellStartupFile: configuration.shellStartupFile, pythonSites: configuration.pythonSites,
                  owner: configuration.root
              )
        else { return EX_CONFIG }
        let paths = ScriptRunnerRunPaths(stateDirectory: configuration.stateDirectory, runId: runId)
        guard Self.closeInheritedFiles(),
              let mark = ScriptRunnerBeginMark(path: paths.mark),
              ScriptRunnerPrivileges.system.become(user),
              chdir(paths.temporary) == 0
        else { return EX_OSERR }
        guard mark.set() else { return EX_OSERR }
        Self.start(interpreter.command(script: paths.script), environment: start.environment)
        mark.clear()
        return EX_OSERR
    }

    /// This process becomes the program, so it returns only when that failed. Signals change in the
    /// same step: `execve` would keep those that this thread blocks. A test passes no flags and gets
    /// a child instead.
    @discardableResult
    static func start(
        _ command: [String], environment: [String: String], flags: Int32 = POSIX_SPAWN_SETEXEC
    ) -> pid_t? {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        guard ScriptRunnerChild.setCleanSignals(&attributes),
              posix_spawnattr_setflags(
                  &attributes, Int16(flags | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
              ) == 0
        else { return nil }
        var process: pid_t = 0
        let variables = environment.map { "\($0.key)=\($0.value)" }.sorted()
        let result = withManagedScriptCStrings(command) { arguments in
            withManagedScriptCStrings(variables) { variables in
                posix_spawn(&process, command[0], nil, &attributes, arguments, variables)
            }
        }
        return result == 0 ? process : nil
    }

    /// Only the runner can have made this file, so nobody else can feed this mode.
    static func readStart(from descriptor: Int32, owner: ScriptRunnerOwner) throws -> ScriptRunnerUserStart {
        let data = try ScriptRunnerFile.contents(
            of: descriptor, maximumBytes: ScriptRunnerUserStart.maximumBytes, owner: owner.userID, group: nil,
            mode: 0o600
        )
        return try JSONDecoder().decode(ScriptRunnerUserStart.self, from: data)
    }

    /// The script gets no file that root opened. Its input is empty.
    private static func closeInheritedFiles() -> Bool {
        let empty = open("/dev/null", O_RDONLY)
        guard empty >= 0, dup2(empty, STDIN_FILENO) == STDIN_FILENO else { return false }
        closeOnStart((STDERR_FILENO + 1)..<max(getdtablesize(), STDERR_FILENO + 2))
        return true
    }

    static func closeOnStart(_ descriptors: Range<Int32>) {
        for descriptor in descriptors { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
    }
}

/// Says that a user's script began. The second half makes the file while it is root, in a directory
/// that only root can change, and its descriptor closes when the script starts. So neither the
/// script nor its user can set or clear it. Empty means begun, and only from just before the
/// interpreter takes over.
struct ScriptRunnerBeginMark {
    private let descriptor: Int32

    /// Nil when the file is already there or cannot be written.
    init?(path: String) {
        descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, S_IRUSR | S_IWUSR)
        guard descriptor >= 0, clear() else { return nil }
    }

    func set() -> Bool { ftruncate(descriptor, 0) == 0 }

    @discardableResult
    func clear() -> Bool { pwrite(descriptor, [UInt8(0x30)], 1, 0) == 1 }

    enum Reading: Equatable {
        case begun
        /// Proof only once nothing of the run is left that could still set the mark.
        case notBegun
        /// The script may have begun, so it must not run again.
        case unclear
    }

    static func read(in runs: ScriptRunnerDirectory, runId: String, owner: ScriptRunnerOwner) -> Reading {
        var status = stat()
        guard fstatat(
            runs.descriptor, runId + "/" + ScriptRunnerRunPaths.markFileName, &status, AT_SYMLINK_NOFOLLOW
        ) == 0 else { return errno == ENOENT ? .notBegun : .unclear }
        guard (status.st_mode & S_IFMT) == S_IFREG, status.st_uid == owner.userID else { return .unclear }
        switch status.st_size {
        case 0: return .begun
        case 1: return .notBegun
        default: return .unclear
        }
    }
}

/// The system calls that change who a process is. Tests supply a model of the kernel's rules,
/// because only root can make the real ones succeed.
struct ScriptRunnerPrivileges {
    var setGroups: (String, gid_t) -> Int32
    var setGroup: (gid_t) -> Int32
    var setUser: (uid_t) -> Int32
    var setEffectiveUser: (uid_t) -> Int32
    var users: () -> [uid_t]
    var groups: () -> [gid_t]

    static var system: ScriptRunnerPrivileges {
        ScriptRunnerPrivileges(
            setGroups: { initgroups($0, Int32(bitPattern: $1)) },
            setGroup: { setgid($0) },
            setUser: { setuid($0) },
            setEffectiveUser: { seteuid($0) },
            users: { [getuid(), geteuid()] },
            groups: { [getgid(), getegid()] }
        )
    }

    /// Groups first: only root can set them. True only when there is no way back to root.
    func become(_ user: ScriptRunnerUser) -> Bool {
        guard user.userID != 0, user.groupID != 0,
              setGroups(user.name, user.groupID) == 0, setGroup(user.groupID) == 0, setUser(user.userID) == 0,
              users().allSatisfy({ $0 == user.userID }), groups().allSatisfy({ $0 == user.groupID })
        else { return false }
        // Root's number could still be saved in the process. Each of these must fail.
        return setEffectiveUser(0) != 0 && setUser(0) != 0 && setGroup(0) != 0
    }
}
