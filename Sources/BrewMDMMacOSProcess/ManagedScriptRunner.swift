import Darwin
import Foundation

/// Runs one managed script as the account this process already runs as. It
/// never raises privilege, uses no helper and refuses to run as root.
package struct MacOSManagedScriptRunner: ManagedScriptRunning {
    private let workspaceRoot: String
    private let limits: ManagedScriptLimits
    private let identity: ManagedScriptProcessIdentity
    private let executablePaths: @Sendable (ManagedScriptInterpreter) -> [String]

    package init(workspaceRoot: String, limits: ManagedScriptLimits) {
        self.init(workspaceRoot: workspaceRoot, limits: limits, identity: .current())
    }

    init(
        workspaceRoot: String,
        limits: ManagedScriptLimits,
        identity: ManagedScriptProcessIdentity,
        executablePaths: @escaping @Sendable (ManagedScriptInterpreter) -> [String] = { $0.executablePaths }
    ) {
        self.workspaceRoot = workspaceRoot
        self.limits = limits
        self.identity = identity
        self.executablePaths = executablePaths
    }

    package func run(_ script: ManagedScript) async -> ManagedScriptResult {
        guard identity.isUnprivileged else { return refused(script, .runningAsRoot) }
        let body = Data(script.body.utf8)
        guard !body.isEmpty, body.count <= limits.bodyBytes, !body.contains(0) else {
            return refused(script, .bodyRejected)
        }
        guard let executable = executablePaths(script.interpreter).first(where: { access($0, X_OK) == 0 }) else {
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
                environment: Self.environment(accountName: NSUserName(), workspace: workspace),
                workingDirectory: workspace.homePath
            ),
            limits: limits
        )
        return ManagedScriptResult(
            script: script,
            outcome: execution.outcome,
            standardOutput: execution.standardOutput,
            standardError: execution.standardError,
            durationMilliseconds: execution.durationMilliseconds
        )
    }

    private func refused(_ script: ManagedScript, _ refusal: ManagedScriptRefusal) -> ManagedScriptResult {
        ManagedScriptResult(script: script, outcome: .refused(refusal))
    }

    /// A closed environment, never a merge from this process. Homebrew is not on
    /// the search path: package changes belong to the policy-admitted operations.
    static func environment(accountName: String, workspace: ManagedScriptWorkspace) -> [String: String] {
        [
            "HOME": workspace.homePath,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "LOGNAME": accountName,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": workspace.temporaryPath,
            "USER": accountName,
        ]
    }
}

struct ManagedScriptProcessIdentity: Sendable {
    let realUserID: uid_t
    let effectiveUserID: uid_t

    static func current() -> Self {
        Self(realUserID: getuid(), effectiveUserID: geteuid())
    }

    var isUnprivileged: Bool { realUserID != 0 && effectiveUserID != 0 }
}

/// A private directory for one run, holding the script file, its home and its
/// temporary directory. The containment lease serialises runs, so anything else
/// under the root is left over from an interrupted run and is removed first.
final class ManagedScriptWorkspace: Sendable {
    let path: String
    let scriptPath: String
    let homePath: String
    let temporaryPath: String

    init(rootPath: String, body: Data, ownerUID: uid_t = geteuid()) throws {
        if mkdir(rootPath, S_IRWXU) != 0, errno != EEXIST { throw ManagedScriptWorkspaceError.unavailable }
        let rootFD = open(rootPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard rootFD >= 0 else { throw ManagedScriptWorkspaceError.unavailable }
        defer { _ = close(rootFD) }
        var status = stat()
        guard fstat(rootFD, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == ownerUID, (status.st_mode & 0o7777) == S_IRWXU
        else { throw ManagedScriptWorkspaceError.unavailable }
        for leftover in (try? FileManager.default.contentsOfDirectory(atPath: rootPath)) ?? [] {
            try? FileManager.default.removeItem(atPath: rootPath + "/" + leftover)
        }

        let name = UUID().uuidString.lowercased()
        path = rootPath + "/" + name
        scriptPath = path + "/script"
        homePath = path + "/home"
        temporaryPath = path + "/tmp"
        guard mkdirat(rootFD, name, S_IRWXU) == 0 else { throw ManagedScriptWorkspaceError.unavailable }
        do {
            try Self.populate(rootFD: rootFD, name: name, body: body)
        } catch {
            try? FileManager.default.removeItem(atPath: path)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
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

enum ManagedScriptWorkspaceError: Error, Equatable, Sendable {
    case unavailable
}
