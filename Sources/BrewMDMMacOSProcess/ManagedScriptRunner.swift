import Darwin
import Foundation
import os

/// Runs only in the existing non-root service account. It never changes
/// credentials, uses a helper or substitutes a different context.
package struct MacOSManagedScriptRunner: ManagedScriptRunning {
    private let workspaceRoot: String
    private let limits: ManagedScriptLimits
    private let serviceAccount: @Sendable () -> ManagedScriptServiceAccount?
    private let processIdentity: @Sendable () -> ManagedScriptProcessIdentity
    private let executablePaths: @Sendable (ManagedScriptPurpose, ManagedScriptInterpreter) -> [String]?

    package init(workspaceRoot: String, limits: ManagedScriptLimits) {
        self.init(workspaceRoot: workspaceRoot, limits: limits, serviceAccount: { ManagedScriptServiceAccount.lookup() })
    }

    init(
        workspaceRoot: String,
        limits: ManagedScriptLimits,
        serviceAccount: @escaping @Sendable () -> ManagedScriptServiceAccount?,
        processIdentity: @escaping @Sendable () -> ManagedScriptProcessIdentity = { .current() },
        executablePaths: @escaping @Sendable (ManagedScriptPurpose, ManagedScriptInterpreter) -> [String]? = {
            purpose, interpreter in
            // A direct interpreter inherits the daemon's network access. No
            // network-denied child context is available for value collection.
            guard purpose == .admin else { return nil }
            return interpreter.executablePaths
        }
    ) {
        self.workspaceRoot = workspaceRoot
        self.limits = limits
        self.serviceAccount = serviceAccount
        self.processIdentity = processIdentity
        self.executablePaths = executablePaths
    }

    package func run(_ script: ManagedScript) async -> ManagedScriptResult {
        guard script.permitsServiceAccountExecution else { return refused(script, .contextUnavailable) }
        let identity = processIdentity()
        guard !identity.hasRootUser else { return refused(script, .runningAsRoot) }
        guard let account = serviceAccount(), identity.matches(account) else {
            return refused(script, .contextUnavailable)
        }
        guard let paths = executablePaths(script.purpose, script.interpreter) else {
            return refused(script, .contextUnavailable)
        }
        let body = Data(script.body.utf8)
        guard !body.isEmpty, body.count <= limits.bodyBytes, !body.contains(0) else {
            return refused(script, .bodyRejected)
        }
        guard let executable = paths.first(where: { access($0, X_OK) == 0 }) else {
            return refused(script, .interpreterUnavailable)
        }
        guard let workspace = try? ManagedScriptWorkspace(rootPath: workspaceRoot, body: body) else {
            return refused(script, .workspaceUnavailable)
        }
        defer { workspace.remove() }
        let execution = await ManagedScriptProcess.run(
            ManagedScriptLaunch(
                executablePath: executable,
                arguments: script.interpreter.arguments(scriptPath: workspace.scriptPath),
                environment: Self.environment(workspace: workspace),
                workingDirectory: workspace.homePath,
                serviceAccount: account
            ),
            bounds: bounds(for: script)
        )
        return ManagedScriptResult(
            script: script,
            outcome: execution.outcome,
            standardOutput: execution.standardOutput,
            standardError: execution.standardError,
            durationMilliseconds: execution.durationMilliseconds
        )
    }

    /// The signed per-run limits, never looser than the limits this runner was
    /// built with.
    private func bounds(for script: ManagedScript) -> ManagedScriptRunBounds {
        let ceiling = limits.timeoutSeconds.multipliedReportingOverflow(by: 1000)
        return ManagedScriptRunBounds(
            outputBytes: min(limits.outputBytes, script.runLimits.outputBytesPerStream),
            timeoutMilliseconds: min(
                ceiling.overflow ? UInt64.max : ceiling.partialValue, script.runLimits.timeoutMilliseconds
            )
        )
    }

    private func refused(_ script: ManagedScript, _ refusal: ManagedScriptRefusal) -> ManagedScriptResult {
        ManagedScriptResult(script: script, outcome: .refused(refusal))
    }

    /// A closed environment, never a merge from this process. Homebrew is not on
    /// the search path: package changes belong to the policy-admitted operations.
    private static func environment(workspace: ManagedScriptWorkspace) -> [String: String] {
        [
            "HOME": workspace.homePath,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "LOGNAME": ManagedScriptServiceAccount.name,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": workspace.temporaryPath,
            "USER": ManagedScriptServiceAccount.name,
        ]
    }
}

struct ManagedScriptServiceAccount: Sendable {
    static let name = "brewmdm"
    let userID: uid_t
    let groupID: gid_t

    static func lookup() -> Self? {
        let recommendedSize = sysconf(_SC_GETPW_R_SIZE_MAX)
        var buffer = [CChar](repeating: 0, count: recommendedSize > 0 ? Int(recommendedSize) : 16 * 1024)
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        let status = buffer.withUnsafeMutableBufferPointer {
            getpwnam_r(name, &entry, $0.baseAddress, $0.count, &result)
        }
        guard status == 0, result != nil else { return nil }
        return Self(userID: entry.pw_uid, groupID: entry.pw_gid)
    }
}

struct ManagedScriptProcessIdentity: Sendable {
    let realUserID: uid_t
    let effectiveUserID: uid_t
    let realGroupID: gid_t
    let effectiveGroupID: gid_t

    static func current() -> Self {
        Self(realUserID: getuid(), effectiveUserID: geteuid(), realGroupID: getgid(), effectiveGroupID: getegid())
    }

    var hasRootUser: Bool { realUserID == 0 || effectiveUserID == 0 }

    func matches(_ account: ManagedScriptServiceAccount) -> Bool {
        account.userID != 0 && account.groupID != 0
            && realUserID == account.userID && effectiveUserID == account.userID
            && realGroupID == account.groupID && effectiveGroupID == account.groupID
    }
}

/// A private directory for one run, holding the script file, its home and its
/// temporary directory. The containment lease serialises runs, so any other run
/// directory under the root is left over from an interrupted run and is removed
/// first. Nothing else under the root is touched.
final class ManagedScriptWorkspace: Sendable {
    let scriptPath: String
    let homePath: String
    let temporaryPath: String
    private let rootPath: String
    private let name: String
    private let ownerUID: uid_t

    init(rootPath: String, body: Data, ownerUID: uid_t = geteuid()) throws {
        if mkdir(rootPath, S_IRWXU) != 0, errno != EEXIST { throw ManagedScriptWorkspaceError.unavailable }
        let rootFD = try Self.openRoot(rootPath, ownerUID: ownerUID)
        defer { _ = close(rootFD) }
        for leftover in ManagedScriptDirectory.entries(of: rootFD) ?? [] where Self.isRunDirectory(leftover, in: rootFD) {
            Self.removeRun(leftover, from: rootFD)
        }

        name = UUID().uuidString.lowercased()
        self.rootPath = rootPath
        self.ownerUID = ownerUID
        let path = rootPath + "/" + name
        scriptPath = path + "/script"
        homePath = path + "/home"
        temporaryPath = path + "/tmp"
        guard mkdirat(rootFD, name, S_IRWXU) == 0 else { throw ManagedScriptWorkspaceError.unavailable }
        do {
            try Self.populate(rootFD: rootFD, name: name, body: body)
        } catch {
            Self.removeRun(name, from: rootFD)
            throw error
        }
    }

    /// A directory that cannot be removed is logged, and the next run tries again.
    func remove() {
        guard let rootFD = try? Self.openRoot(rootPath, ownerUID: ownerUID) else {
            Self.logRemovalFailure()
            return
        }
        defer { _ = close(rootFD) }
        Self.removeRun(name, from: rootFD)
    }

    private static func removeRun(_ name: String, from rootFD: Int32) {
        if !ManagedScriptDirectory.remove(name, from: rootFD) { logRemovalFailure() }
    }

    private static func logRemovalFailure() {
        Logger(subsystem: "app.brewmdm", category: "containment").error("managed-script-workspace-removal-failed")
    }

    /// Runs are named by a lowercase UUID and are always directories.
    private static func isRunDirectory(_ name: String, in rootFD: Int32) -> Bool {
        guard UUID(uuidString: name)?.uuidString.lowercased() == name else { return false }
        var status = stat()
        return fstatat(rootFD, name, &status, AT_SYMLINK_NOFOLLOW) == 0 && (status.st_mode & S_IFMT) == S_IFDIR
    }

    private static func openRoot(_ path: String, ownerUID: uid_t) throws -> Int32 {
        let rootFD = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard rootFD >= 0 else { throw ManagedScriptWorkspaceError.unavailable }
        var status = stat()
        guard fstat(rootFD, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == ownerUID, (status.st_mode & 0o7777) == S_IRWXU
        else {
            _ = close(rootFD)
            throw ManagedScriptWorkspaceError.unavailable
        }
        return rootFD
    }

    private static func populate(rootFD: Int32, name: String, body: Data) throws {
        let directoryFD = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw ManagedScriptWorkspaceError.unavailable }
        defer { _ = close(directoryFD) }
        guard mkdirat(directoryFD, "home", S_IRWXU) == 0, mkdirat(directoryFD, "tmp", S_IRWXU) == 0 else {
            throw ManagedScriptWorkspaceError.unavailable
        }
        let scriptFD = openat(
            directoryFD, "script", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR
        )
        guard scriptFD >= 0 else { throw ManagedScriptWorkspaceError.unavailable }
        defer { _ = close(scriptFD) }
        try body.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(scriptFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw ManagedScriptWorkspaceError.unavailable }
                offset += written
            }
        }
    }
}

/// Removal relative to a directory descriptor. No path is resolved and no
/// symbolic link is followed, so nothing outside the directory is reached.
enum ManagedScriptDirectory {
    /// Each level holds a descriptor. A local guard, not a protocol bound.
    private static let maximumDepth = 64

    static func entries(of directory: Int32) -> [String]? {
        // A descriptor of its own, so reading does not move a shared offset.
        let reading = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard reading >= 0, let stream = fdopendir(reading) else {
            if reading >= 0 { _ = close(reading) }
            return nil
        }
        defer { _ = closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    /// True when nothing of that name remains.
    static func remove(_ name: String, from parent: Int32, depth: Int = 0) -> Bool {
        var status = stat()
        guard fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard (status.st_mode & S_IFMT) == S_IFDIR else { return unlinkat(parent, name, 0) == 0 }
        guard depth < maximumDepth else { return false }
        // A script can leave a directory its own account cannot read.
        _ = fchmodat(parent, name, S_IRWXU, AT_SYMLINK_NOFOLLOW)
        let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { return false }
        defer { _ = close(directory) }
        guard let children = entries(of: directory) else { return false }
        var emptied = true
        for child in children where !remove(child, from: directory, depth: depth + 1) { emptied = false }
        return emptied && unlinkat(parent, name, AT_REMOVEDIR) == 0
    }
}

enum ManagedScriptWorkspaceError: Error, Equatable, Sendable {
    case unavailable
}
