import BrewMDMManagedScript
import BrewMDMProtocol
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing

@testable import BrewMDMMacOSProcess

/// A child that stops on SIGTERM ends inside this. Two seconds below the grace, so
/// a child that never got the signal and was killed at the grace fails it.
private let withinGraceNanoseconds = ManagedScriptProcess.terminationGraceNanoseconds - 2_000_000_000

private final class InterpreterSelection: Sendable {
    let reached = Mutex(false)
}

@Suite("managed script runner")
struct ManagedScriptRunnerTests {
    @Test("each interpreter runs the script and reports its output and exit status", arguments: [
        ManagedScriptInterpreter.zsh, .bash,
    ])
    func capturesOutputAndExitStatus(interpreter: ManagedScriptInterpreter) async throws {
        let root = try WorkspaceRoot()
        let script = makeScript("echo out; echo err >&2; exit 7", interpreter: interpreter)

        let transitions = Mutex<[Bool]>([])
        let result = try await root.run(script, activityChanged: { active in
            transitions.withLock { $0.append(active) }
        })

        #expect(transitions.withLock { $0 } == [true, false])
        #expect(result.outcome == .exited(status: 7))
        #expect(result.standardOutput == ManagedScriptOutput(text: "out\n", truncated: false))
        #expect(result.standardError == ManagedScriptOutput(text: "err\n", truncated: false))
        #expect(result.identity == script.identity)
        #expect(result.revision == script.revision)
    }

    @Test("no interpreter comes from Homebrew or from the stub that asks to install developer tools", arguments: [
        (ManagedScriptInterpreter.zsh, "/bin/zsh"), (.bash, "/bin/bash"),
        (.python3, "/Library/Developer/CommandLineTools/usr/bin/python3"),
    ])
    func interpretersAreAFixedList(interpreter: ManagedScriptInterpreter, path: String) {
        #expect(interpreter.executablePaths == [path])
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
        ManagedScriptProcessIdentity(realUserID: 0, effectiveUserID: 0, realGroupID: 501, effectiveGroupID: 501),
        ManagedScriptProcessIdentity(realUserID: 0, effectiveUserID: 501, realGroupID: 501, effectiveGroupID: 501),
        ManagedScriptProcessIdentity(realUserID: 501, effectiveUserID: 0, realGroupID: 501, effectiveGroupID: 501),
    ])
    func refusesRoot(identity: ManagedScriptProcessIdentity) async throws {
        let root = try WorkspaceRoot()
        let marker = root.parent + "/marker"
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: root.path, limits: try limits(),
            serviceAccount: { fixtureServiceAccount() }, processIdentity: { identity }
        )

        let result = await runner.run(makeScript("touch '\(marker)'"))

        #expect(result.outcome == .refused(.runningAsRoot))
        #expect(!FileManager.default.fileExists(atPath: marker))
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("an administrator script cannot be launched in place of its signed context", arguments: [
        ManagedScriptExecutionContext.coordinatorRoot, .signedInUser, .daemonNonRoot,
    ])
    func refusesUnavailableAdminContext(context: ManagedScriptExecutionContext) async throws {
        let root = try WorkspaceRoot()
        let script = ManagedScript(
            identity: "10000000-0000-4000-8000-000000000001", revision: 1, purpose: .admin,
            interpreter: .bash, executionContext: context, schedule: .once,
            runLimits: ManagedScriptRunLimits(timeoutMilliseconds: 5_000, outputBytesPerStream: 128),
            body: "printf 'started\\n'"
        )

        let result = try await root.run(script)

        #expect(result.outcome == .refused(.contextUnavailable))
        #expect(result.standardOutput == .empty)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("each service identity field is checked before interpreter selection", arguments: [
        ManagedScriptProcessIdentity(realUserID: 502, effectiveUserID: 501, realGroupID: 501, effectiveGroupID: 501),
        ManagedScriptProcessIdentity(realUserID: 501, effectiveUserID: 502, realGroupID: 501, effectiveGroupID: 501),
        ManagedScriptProcessIdentity(realUserID: 501, effectiveUserID: 501, realGroupID: 502, effectiveGroupID: 501),
        ManagedScriptProcessIdentity(realUserID: 501, effectiveUserID: 501, realGroupID: 501, effectiveGroupID: 502),
        ManagedScriptProcessIdentity(realUserID: 502, effectiveUserID: 502, realGroupID: 501, effectiveGroupID: 501),
        ManagedScriptProcessIdentity(realUserID: 501, effectiveUserID: 501, realGroupID: 502, effectiveGroupID: 502),
        ManagedScriptProcessIdentity(realUserID: 501, effectiveUserID: 501, realGroupID: 501, effectiveGroupID: 501),
    ])
    func differentCredentialsFailClosed(identity: ManagedScriptProcessIdentity) async throws {
        let root = try WorkspaceRoot()
        let selection = InterpreterSelection()
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: root.path, limits: try limits(),
            serviceAccount: { ManagedScriptServiceAccount(userID: 501, groupID: 501) },
            processIdentity: { identity },
            executablePaths: { _, _ in
                selection.reached.withLock { $0 = true }
                return [] // Recording boundary: never return an executable.
            }
        )
        let result = await runner.run(makeScript("fixture-marker"))
        let matches = identity.realUserID == 501 && identity.effectiveUserID == 501
            && identity.realGroupID == 501 && identity.effectiveGroupID == 501
        let reachedSelection = selection.reached.withLock { $0 }
        #expect(reachedSelection == matches)
        #expect(result.outcome == .refused(matches ? .interpreterUnavailable : .contextUnavailable))
        #expect(result.standardOutput == .empty)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("the signed timeout bounds the run to the millisecond when it is tighter than the runner's")
    func signedTimeoutBoundsRun() async throws {
        let result = try await WorkspaceRoot().run(makeScript("sleep 5", timeoutMilliseconds: 1500))

        #expect(result.outcome == .timedOut)
        #expect(result.durationMilliseconds >= 1500)
        #expect(result.durationMilliseconds < 5000)
    }

    @Test("the signed output bound caps each stream when it is tighter than the runner's")
    func signedOutputBoundCapsStreams() async throws {
        let result = try await WorkspaceRoot().run(
            makeScript("printf 'ab\\ncdefgh\\n'; printf 'xy\\nzzzzzz\\n' >&2", outputBytesPerStream: 4)
        )

        #expect(result.outcome == .exited(status: 0))
        #expect(result.standardOutput == ManagedScriptOutput(text: "ab\n", truncated: true))
        #expect(result.standardError == ManagedScriptOutput(text: "xy\n", truncated: true))
        #expect(result.outputBytesPerStream == 4)
    }

    @Test("the production interpreter choice launches attribute collection as well as administrator tasks")
    func productionPathsAdmitAttributeCollection() async throws {
        let root = try WorkspaceRoot()
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: root.path, limits: try limits(), serviceAccount: { fixtureServiceAccount() }
        )
        let result = await runner.run(makeScript("printf 'collected\\n'"))
        withExtendedLifetime(root) {}
        #expect(result.outcome == .exited(status: 0))
        #expect(result.standardOutput == ManagedScriptOutput(text: "collected\n", truncated: false))
    }

    @Test("the production launch boundary creates nothing when the workspace cannot be made")
    func productionBoundaryRefusesWithoutWorkspace() async throws {
        let root = try WorkspaceRoot()
        // Value collection may use the network now, so the refusal comes from
        // the missing workspace parent, before any body is written.
        let missing = root.parent + "/missing/runs"
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: missing, limits: try limits(), serviceAccount: { fixtureServiceAccount() }
        )
        let result = await runner.run(makeScript("fixture-marker"))
        withExtendedLifetime(root) {}
        #expect(result.outcome == .refused(.workspaceUnavailable))
        #expect(result.standardOutput == .empty)
        #expect(result.standardError == .empty)
        #expect(!FileManager.default.fileExists(atPath: missing))
    }

    @Test("a collected value that reads as a command stays data, and nothing runs it", .timeLimit(.minutes(1)))
    func collectedValueStaysData() async throws {
        let root = try WorkspaceRoot()
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: root.path, limits: try limits(), serviceAccount: { fixtureServiceAccount() }
        )
        let marker = root.parent + "/m"
        let value = "$(/usr/bin/touch \(marker))"
        let result = await runner.run(makeScript("printf '%s\\n' '\(value)'"))
        let run = ManagedScriptRun(binding: ManagedScriptRunBinding(
            instanceId: "20000000-0000-4000-8000-000000000002", deviceId: "30000000-0000-4000-8000-000000000003",
            effectiveRevision: 1, runId: "40000000-0000-4000-8000-000000000004", startedAt: 1
        ), result: result)
        let record = try decodeManagedScriptResultV1(ManagedScriptResultRecordV1.encode(run, limits: .pinned))
        #expect(record.attribute?.value == .string(value))
        #expect(!FileManager.default.fileExists(atPath: marker))
        withExtendedLifetime(root) {}
    }

    @Test("a missing interpreter is a refusal, not an exit status")
    func refusesMissingInterpreter() async throws {
        let root = try WorkspaceRoot()
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: root.path, limits: try limits(), serviceAccount: { fixtureServiceAccount() },
            executablePaths: { _, _ in ["/nonexistent/interpreter"] }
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

    @Test("each stream withholds its own cut line and the script still finishes", arguments: [false, true])
    func truncatesOutput(truncateStandardError: Bool) async throws {
        let root = try WorkspaceRoot()
        let body = "printf 'out\\n'; printf 'err\\n' >&2; head -c 500000 /dev/zero | tr '\\0' a"
            + (truncateStandardError ? " >&2; printf done" : "; printf done >&2") + "; exit 4"

        let result = try await root.run(makeScript(body), limits: try limits(outputBytes: 1000))

        #expect(result.outcome == .exited(status: 4))
        #expect(result.standardOutput == ManagedScriptOutput(
            text: truncateStandardError ? "out\ndone" : "out\n", truncated: !truncateStandardError
        ))
        #expect(result.standardError == ManagedScriptOutput(
            text: truncateStandardError ? "err\n" : "err\ndone", truncated: truncateStandardError
        ))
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
        let stale = root.path + "/" + UUID().uuidString.lowercased()
        try FileManager.default.createDirectory(atPath: stale + "/home", withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(filePath: stale + "/script"))
        let outside = root.parent + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: URL(filePath: outside + "/file"))

        // A directory the account cannot read, and a link out of the workspace.
        let result = try await root.run(makeScript("""
        touch "$TMPDIR/file" && mkdir "$HOME/locked" && touch "$HOME/locked/file" && chmod 000 "$HOME/locked"
        ln -s '\(outside)' "$HOME/link"
        """))

        #expect(result.outcome == .exited(status: 0))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: outside + "/file"))
    }

    @Test("the clean-up touches only run directories")
    func cleanUpTouchesOnlyRunDirectories() async throws {
        let root = try WorkspaceRoot()
        try FileManager.default.createDirectory(
            atPath: root.path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let names = [
            UUID().uuidString.lowercased(), UUID().uuidString.uppercased(), "kept", "kept-file",
        ]
        try Data("x".utf8).write(to: URL(filePath: root.path + "/" + names[0]))
        try FileManager.default.createDirectory(atPath: root.path + "/" + names[1], withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: root.path + "/" + names[2], withIntermediateDirectories: false)
        try Data("x".utf8).write(to: URL(filePath: root.path + "/" + names[3]))

        let result = try await root.run(makeScript("exit 0"))

        #expect(result.outcome == .exited(status: 0))
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: root.path)) == Set(names))
    }

    @Test("a script that stops on SIGTERM gets the signal and ends well inside the grace", .timeLimit(.minutes(1)))
    func terminationSignalReachesScript() async throws {
        let root = try WorkspaceRoot()
        let ready = root.parent + "/ready"
        let marker = root.parent + "/marker"
        let bounds = try limits(timeoutSeconds: 45)
        let body = """
        trap "echo trapped >> '\(marker)'; exit 0" TERM
        echo ready > '\(ready)'
        while :; do sleep 0.1; done
        """
        let task = Task { try await root.run(makeScript(body), limits: bounds) }
        try await waitForFile(ready)
        let cancelled = DispatchTime.now().uptimeNanoseconds
        task.cancel()

        let result = try await task.value
        #expect(result.outcome == .cancelled)
        #expect(DispatchTime.now().uptimeNanoseconds - cancelled < withinGraceNanoseconds)
        #expect(try String(contentsOfFile: marker, encoding: .utf8) == "trapped\n")
    }

    @Test("a job in its own group is ended when the script exits at once", .timeLimit(.minutes(1)))
    func jobOfAnAlreadyExitedScriptIsEnded() async throws {
        let root = try WorkspaceRoot()
        let pids = root.parent + "/pids"
        // The job is orphaned before a parentage observation can see it, and is
        // outside the script's process group. Only the session still names it.
        let body = """
        set -m
        /bin/sh -c "trap '' TERM; while :; do sleep 1; done" > /dev/null 2>&1 &
        echo $! > '\(pids)'
        """

        let result = try await root.run(makeScript(body))

        #expect(result.outcome == .exited(status: 0))
        try await expectGone(pidsIn: pids, count: 1)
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

        let started = DispatchTime.now().uptimeNanoseconds
        let result = try await root.run(
            makeScript("sleep 300 &\necho $! > '\(pids)'\necho done"),
            limits: try limits(timeoutSeconds: 45)
        )

        #expect(result.outcome == .exited(status: 0))
        #expect(result.standardOutput.text == "done\n")
        #expect(DispatchTime.now().uptimeNanoseconds - started < withinGraceNanoseconds)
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
        let cancelled = DispatchTime.now().uptimeNanoseconds
        task.cancel()

        let result = try await task.value
        #expect(result.outcome == .cancelled)
        #expect(DispatchTime.now().uptimeNanoseconds - cancelled < withinGraceNanoseconds)
        try await expectGone(pidsIn: pids, count: 1)
    }

    @Test("only the script libraries and the script job name the script runtime")
    func runtimeStaysInTheScriptLibraries() throws {
        // Exactly these. The library is shared by the service account's runtime and the root job.
        let scriptTargets: Set = ["BrewMDMMacOSProcess", "BrewMDMManagedScript", "BrewMDMScriptRunner"]
        // Exactly these files may import the library, and may name nothing of the runtime.
        let importers = [
            // Reads an attribute's value with the parser that the root job uses too.
            "BrewMDMReportingTransport/CustomAttributeRunOutput.swift",
            // Installs the fixed zsh start-up file that the root job compares.
            "BrewMDMDaemon/BrewMDMInstallLifecycle.swift",
        ]
        let sources = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        let targets = Set(try FileManager.default.contentsOfDirectory(atPath: sources.path)
            .filter { !$0.hasPrefix(".") })
        #expect(scriptTargets.isSubset(of: targets))
        let checked = targets.subtracting(scriptTargets)
        // The root helper, the companion with its user agent, the conformance probe and the daemon side.
        for expected in [
            "BrewMDMRootHelper", "BrewMDMApp", "BrewMDMServiceLifecycle", "BrewMDMConformanceProbe",
            "BrewMDMDaemon", "BrewMDMContainmentExecutor",
        ] {
            #expect(checked.contains(expected), "\(expected) is not checked")
        }
        for target in scriptTargets.intersection(targets) {
            let named = try sourceFiles(in: sources.appending(path: target)).flatMap { try runtimeLines($0) }
            #expect(!named.isEmpty, "\(target) no longer names the script runtime")
        }
        let importerPaths = Set(importers.map { sources.appending(path: $0).path })
        var imported: Set<String> = []
        for target in checked {
            let files = try sourceFiles(in: sources.appending(path: target))
            #expect(!files.isEmpty)
            for file in files {
                let lines = try runtimeLines(file)
                if importerPaths.contains(file.path), lines == ["import BrewMDMManagedScript"] {
                    imported.insert(file.path)
                } else {
                    #expect(lines.isEmpty, "\(target)/\(file.lastPathComponent) names the script runtime")
                }
            }
        }
        #expect(imported == importerPaths)
    }

    private func runtimeLines(_ file: URL) throws -> [String] {
        try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline)
            .filter { $0.contains("ManagedScript") }.map(String.init)
    }

    private func sourceFiles(in directory: URL) throws -> [URL] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.path)
            .filter { path in [".swift", ".c", ".h"].contains { path.hasSuffix($0) } }
            .map { directory.appending(path: $0) }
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
    func run(
        _ script: ManagedScript, limits bounds: ManagedScriptLimits? = nil,
        activityChanged: @escaping @Sendable (Bool) -> Void = { _ in }
    ) async throws -> ManagedScriptResult {
        var runner = MacOSManagedScriptRunner(
            workspaceRoot: path, limits: try bounds ?? limits(), serviceAccount: { fixtureServiceAccount() },
            // Exercise the process mechanics independently of production admission.
            executablePaths: { _, interpreter in interpreter.executablePaths }
        )
        runner.activityChanged = activityChanged
        let result = await runner.run(script)
        withExtendedLifetime(self) {}
        return result
    }

    deinit {
        try? FileManager.default.removeItem(atPath: parent)
    }
}

// Exercise the real child without asking the test runner to provision or switch accounts.
private func fixtureServiceAccount() -> ManagedScriptServiceAccount {
    ManagedScriptServiceAccount(userID: getuid(), groupID: getgid())
}

private func limits(
    bodyBytes: Int = 4096, outputBytes: Int = 4096, timeoutSeconds: UInt64 = 30
) throws -> ManagedScriptLimits {
    try #require(ManagedScriptLimits(
        bodyBytes: bodyBytes, outputBytes: outputBytes, timeoutSeconds: timeoutSeconds
    ))
}

/// Generous signed limits, so the runner's own limits decide unless a test
/// tightens them.
private func makeScript(
    _ body: String,
    interpreter: ManagedScriptInterpreter = .bash,
    timeoutMilliseconds: UInt64 = 600_000,
    outputBytesPerStream: Int = 65_536
) -> ManagedScript {
    ManagedScript(
        identity: "10000000-0000-4000-8000-000000000001", revision: 3,
        purpose: .attribute(ManagedScriptAttributeBinding(
            definitionId: "20000000-0000-4000-8000-000000000001", valueType: .string
        )),
        interpreter: interpreter, executionContext: .daemonNonRoot, schedule: .once,
        runLimits: ManagedScriptRunLimits(
            timeoutMilliseconds: timeoutMilliseconds, outputBytesPerStream: outputBytesPerStream
        ),
        body: body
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
