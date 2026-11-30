import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("managed script runner")
struct ManagedScriptRunnerTests {
    @Test("each interpreter runs the script and reports its output and exit status", arguments: [
        ManagedScriptInterpreter.zsh, .bash,
    ])
    func capturesOutputAndExitStatus(interpreter: ManagedScriptInterpreter) async throws {
        let root = try WorkspaceRoot()
        let script = makeScript("echo out; echo err >&2; exit 7", interpreter: interpreter)

        let result = try await root.run(script)

        #expect(result.outcome == .exited(status: 7))
        #expect(result.standardOutput == ManagedScriptOutput(text: "out\n", truncated: false))
        #expect(result.standardError == ManagedScriptOutput(text: "err\n", truncated: false))
        #expect(result.identity == script.identity)
        #expect(result.revision == script.revision)
    }

    @Test("a death by signal is not an exit status")
    func reportsSignal() async throws {
        let result = try await WorkspaceRoot().run(makeScript("kill -9 $$"))
        #expect(result.outcome == .signalled(signal: SIGKILL))
    }

    @Test("the duration covers the run")
    func reportsDuration() async throws {
        let result = try await WorkspaceRoot().run(makeScript("sleep 1"))
        #expect(result.outcome == .exited(status: 0))
        #expect(result.durationMilliseconds >= 1000)
    }

    @Test("a root identity is refused before anything is written or launched", arguments: [
        ManagedScriptProcessIdentity(realUserID: 0, effectiveUserID: 0),
        ManagedScriptProcessIdentity(realUserID: 0, effectiveUserID: 501),
        ManagedScriptProcessIdentity(realUserID: 501, effectiveUserID: 0),
    ])
    func refusesRoot(identity: ManagedScriptProcessIdentity) async throws {
        let root = try WorkspaceRoot()
        let marker = root.parent + "/marker"
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: root.path, limits: try limits(), identity: identity
        )

        let result = await runner.run(makeScript("touch '\(marker)'"))

        #expect(result.outcome == .refused(.runningAsRoot))
        #expect(!FileManager.default.fileExists(atPath: marker))
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("a missing interpreter is a refusal, not an exit status")
    func refusesMissingInterpreter() async throws {
        let root = try WorkspaceRoot()
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: root.path, limits: try limits(), identity: .current(),
            executablePaths: { _ in ["/nonexistent/interpreter"] }
        )
        let result = await runner.run(makeScript("exit 0"))
        #expect(result.outcome == .refused(.interpreterUnavailable))
    }

    @Test("the body bound is exact, and an empty body or one with a NUL is refused")
    func refusesBodyOutsideBound() async throws {
        let root = try WorkspaceRoot()
        var outcomes: [ManagedScriptOutcome] = []
        for body in ["exit 3", "exit 33", "", "a\u{0}b"] {
            outcomes.append(try await root.run(makeScript(body), limits: try limits(bodyBytes: 6)).outcome)
        }
        #expect(outcomes == [
            .exited(status: 3), .refused(.bodyRejected), .refused(.bodyRejected), .refused(.bodyRejected),
        ])
    }

    @Test("a workspace root that others can read is refused")
    func refusesUnsafeWorkspaceRoot() async throws {
        let root = try WorkspaceRoot()
        try FileManager.default.createDirectory(
            atPath: root.path, withIntermediateDirectories: false
        )
        #expect(chmod(root.path, 0o755) == 0)
        let result = try await root.run(makeScript("exit 0"))
        #expect(result.outcome == .refused(.workspaceUnavailable))
    }

    @Test("output past the bound is discarded and the script still finishes")
    func truncatesOutput() async throws {
        let root = try WorkspaceRoot()

        let result = try await root.run(
            makeScript("head -c 500000 /dev/zero | tr '\\0' a; echo err >&2; exit 4"),
            limits: try limits(outputBytes: 1000)
        )

        #expect(result.outcome == .exited(status: 4))
        #expect(result.standardOutput.truncated)
        #expect(result.standardOutput.text == String(repeating: "a", count: 1000))
        #expect(result.standardError == ManagedScriptOutput(text: "err\n", truncated: false))
    }

    @Test("output is masked by key before it leaves the runner")
    func masksOutput() async throws {
        let result = try await WorkspaceRoot().run(
            makeScript("echo 'API_TOKEN=abc'; echo 'password: def' >&2")
        )
        #expect(result.standardOutput.text == "API_TOKEN=[REDACTED]\n")
        #expect(result.standardError.text == "password:[REDACTED]\n")
    }

    @Test("the environment is closed and the home and working directory are the run's own")
    func environmentIsClosed() async throws {
        let root = try WorkspaceRoot()
        let body = "/usr/bin/env -u PWD -u OLDPWD -u SHLVL -u _ | cut -d= -f1 | sort | tr '\\n' ' '; "
            + "echo; echo \"$HOME\"; pwd -P; echo \"$PATH\""

        let result = try await root.run(makeScript(body))

        let lines = result.standardOutput.text.split(separator: "\n").map(String.init)
        try #require(lines.count == 4)
        let names = lines[0].split(separator: " ").map(String.init)
        #expect(Set(names) == ["HOME", "LANG", "LC_ALL", "LOGNAME", "PATH", "TMPDIR", "USER"])
        #expect(lines[1].hasPrefix(root.path + "/"))
        #expect(lines[2] == lines[1])
        #expect(lines[3] == "/usr/bin:/bin:/usr/sbin:/sbin")
    }

    @Test("the body is not in the process arguments")
    func bodyIsNotAnArgument() async throws {
        let result = try await WorkspaceRoot().run(
            makeScript("# body-marker\n/bin/ps -o args= -p $$")
        )
        #expect(result.outcome == .exited(status: 0))
        #expect(result.standardOutput.text.contains("/script"))
        #expect(!result.standardOutput.text.contains("body-marker"))
    }

    @Test("a run leaves nothing behind and clears what an interrupted run left")
    func workspaceIsRemoved() async throws {
        let root = try WorkspaceRoot()
        try FileManager.default.createDirectory(
            atPath: root.path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(atPath: root.path + "/stale/home", withIntermediateDirectories: true)

        let result = try await root.run(makeScript("touch \"$HOME/file\" \"$TMPDIR/file\""))

        #expect(result.outcome == .exited(status: 0))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test("a timeout ends the script and every process it started", .timeLimit(.minutes(1)))
    func timeoutEndsEveryProcess() async throws {
        let root = try WorkspaceRoot()
        let pids = root.parent + "/pids"
        // Job control puts the first job in a process group of its own, so a
        // group signal alone does not reach it. The second stays in the group.
        // Both ignore SIGTERM.
        let body = """
        set -m
        /bin/sh -c "trap '' TERM; while :; do sleep 1; done" &
        echo $! >> '\(pids)'
        set +m
        /bin/sh -c "trap '' TERM; while :; do sleep 1; done" &
        echo $! >> '\(pids)'
        echo started
        while :; do sleep 1; done
        """

        let result = try await root.run(makeScript(body), limits: try limits(timeoutSeconds: 2))

        #expect(result.outcome == .timedOut)
        #expect(result.standardOutput.text == "started\n")
        #expect(result.durationMilliseconds >= 2000)
        try await expectGone(pidsIn: pids, count: 2)
    }

    @Test("a process left running does not hold the run open and is ended with it", .timeLimit(.minutes(1)))
    func leftoverProcessIsEnded() async throws {
        let root = try WorkspaceRoot()
        let pids = root.parent + "/pids"

        let result = try await root.run(
            makeScript("sleep 300 &\necho $! > '\(pids)'\necho done"),
            limits: try limits(timeoutSeconds: 45)
        )

        #expect(result.outcome == .exited(status: 0))
        #expect(result.standardOutput.text == "done\n")
        try await expectGone(pidsIn: pids, count: 1)
    }

    @Test("cancellation ends the script", .timeLimit(.minutes(1)))
    func cancellationEndsScript() async throws {
        let root = try WorkspaceRoot()
        let pids = root.parent + "/pids"
        let bounds = try limits(timeoutSeconds: 45)
        let task = Task {
            try await root.run(makeScript("echo $$ > '\(pids)'; exec sleep 300"), limits: bounds)
        }
        try await waitForFile(pids)
        task.cancel()

        let result = try await task.value
        #expect(result.outcome == .cancelled)
        try await expectGone(pidsIn: pids, count: 1)
    }

    @Test("no privileged or user-facing component names the script runtime")
    func runtimeStaysInTheContainmentLibrary() throws {
        let sources = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        let library = try sourceFiles(in: sources.appending(path: "BrewMDMMacOSProcess"))
            .filter { try String(contentsOf: $0, encoding: .utf8).contains("ManagedScript") }
        #expect(!library.isEmpty)
        for component in [
            "BrewMDMRootHelper", "BrewMDMEndpointApply", "BrewMDMServiceLifecycle", "BrewMDMXPC", "BrewMDMApp",
            "BrewMDMCLI", "BrewMDMCommandObserver",
        ] {
            let files = try sourceFiles(in: sources.appending(path: component))
            #expect(!files.isEmpty)
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                #expect(!text.contains("ManagedScript"), "\(file.lastPathComponent) names the script runtime")
            }
        }
    }

    private func sourceFiles(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }
}

private final class WorkspaceRoot: Sendable {
    let parent: String
    /// Not created: the runner makes it, private to the account.
    let path: String

    init() throws {
        parent = "/private/tmp/brewmdm-managed-script-\(UUID().uuidString)"
        path = parent + "/runs"
        try FileManager.default.createDirectory(
            atPath: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
    }

    /// The fixture outlives the run, so its directory does too.
    func run(_ script: ManagedScript, limits bounds: ManagedScriptLimits? = nil) async throws -> ManagedScriptResult {
        let runner = MacOSManagedScriptRunner(workspaceRoot: path, limits: try bounds ?? limits())
        let result = await runner.run(script)
        withExtendedLifetime(self) {}
        return result
    }

    deinit {
        try? FileManager.default.removeItem(atPath: parent)
    }
}

private func limits(
    bodyBytes: Int = 4096, outputBytes: Int = 4096, timeoutSeconds: UInt64 = 30
) throws -> ManagedScriptLimits {
    try #require(ManagedScriptLimits(
        bodyBytes: bodyBytes, outputBytes: outputBytes, timeoutSeconds: timeoutSeconds
    ))
}

private func makeScript(_ body: String, interpreter: ManagedScriptInterpreter = .bash) -> ManagedScript {
    ManagedScript(
        identity: "10000000-0000-4000-8000-000000000001", revision: 3,
        interpreter: interpreter, schedule: .once, body: body
    )
}

private func waitForFile(_ path: String) async throws {
    for _ in 0..<500 {
        if let text = try? String(contentsOfFile: path, encoding: .utf8), text.hasSuffix("\n") { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("the script did not start")
}

private func expectGone(pidsIn path: String, count: Int) async throws {
    let pids = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").compactMap { pid_t($0) }
    try #require(pids.count == count)
    for pid in pids {
        var gone = false
        for _ in 0..<100 where !gone {
            errno = 0
            gone = kill(pid, 0) == -1 && errno == ESRCH
            if !gone { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(gone, "a process the script started is still running")
        if !gone { _ = kill(pid, SIGKILL) }
    }
}
