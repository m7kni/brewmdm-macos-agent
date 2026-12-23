import BrewMDMManagedScript
import BrewMDMProtocol
import Dispatch
import Foundation
import os

/// Where one run keeps its files. Both halves of a user's run work these out for themselves.
struct ScriptRunnerRunPaths: Sendable {
    static let scriptFileName = "script"
    static let startFileName = "start"
    static let temporaryDirectoryName = "tmp"
    static let markFileName = "begun"

    let script: String
    let temporary: String
    let mark: String

    init(stateDirectory: String, runId: String) {
        let directory = [stateDirectory, ScriptRunnerPaths.runsDirectory, runId].joined(separator: "/")
        script = directory + "/" + Self.scriptFileName
        temporary = directory + "/" + Self.temporaryDirectoryName
        mark = directory + "/" + Self.markFileName
    }
}

/// Runs one script and says how it went.
struct ScriptRunnerRun {
    private typealias Vocabulary = ScriptWorkVocabularyV1
    private typealias Paths = ScriptRunnerRunPaths

    let configuration: ScriptRunnerConfiguration
    let runs: ScriptRunnerDirectory
    let entry: ScriptWorkEntryV1
    let identity: ScriptRunnerRunIdentity
    /// Nil for root.
    let user: ScriptRunnerUser?

    /// `record` writes down the process. The script is let go only when that worked. The caller
    /// adds the times and removes the run's directory.
    ///
    /// Nil when the script certainly never began and nobody is signed in any more: it can wait for
    /// the next person.
    func execute(record: (ManagedScriptProcessIdentifier) throws -> Void) -> ScriptWorkRunV1? {
        guard let interpreter = ScriptRunnerInterpreter.find(
            entry.interpreter, shellStartupFile: configuration.shellStartupFile,
            pythonSites: configuration.pythonSites, owner: configuration.root
        ) else {
            // The result has no room for a reason. For zsh it is most often another /etc/zshenv,
            // and for python3 a package that others can change.
            Logger(subsystem: "app.brewmdm", category: "script-runner")
                .error("interpreter-unavailable: \(entry.interpreter, privacy: .public)")
            return identity.result(outcome: Vocabulary.outcomeInterpreterUnavailable)
        }
        guard let child = try? prepare(interpreter) else { return neverBegan() }
        do {
            guard let process = ManagedScriptProcessIdentifier.current(child.processIdentifier) else {
                throw ScriptRunnerFileError.unavailable
            }
            try record(process)
        } catch {
            child.abandon()
            return neverBegan()
        }
        return finish(child)
    }

    private var userIsGone: Bool { user != nil && configuration.signedInUser() == nil }

    private func neverBegan() -> ScriptWorkRunV1? {
        userIsGone ? nil : identity.result(outcome: Vocabulary.outcomeStartFailed)
    }

    /// Everything is made new, through the open directory, before anything can run. The directory and
    /// the script stay root's, so a user can change neither the text that runs nor a name that root
    /// uses.
    private func prepare(_ interpreter: ScriptRunnerInterpreter) throws -> ScriptRunnerChild {
        let root = configuration.root
        let paths = Paths(stateDirectory: configuration.stateDirectory, runId: identity.runId)
        let directory = try runs.newChild(identity.runId, owner: root, mode: user == nil ? 0o700 : 0o711)
        try directory.create(
            Paths.scriptFileName, with: Data(entry.body.utf8), owner: root, mode: 0o400, reader: user?.userID
        )
        let temporary = try directory.newChild(Paths.temporaryDirectoryName, owner: root, mode: 0o700)
        let environment = self.environment(temporaryDirectory: paths.temporary)
        guard let user else {
            return try ScriptRunnerChild.startSuspended(
                interpreter.command(script: paths.script), environment: environment,
                workingDirectory: paths.temporary
            )
        }

        try temporary.give(to: user.owner)
        let start = ScriptRunnerUserStart(interpreter: entry.interpreter, environment: environment)
        try directory.create(
            Paths.startFileName, with: try ScriptRunnerState.encode(start), owner: root, mode: 0o600
        )
        let input = openat(directory.descriptor, Paths.startFileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard input >= 0 else { throw ScriptRunnerFileError.unavailable }
        defer { _ = close(input) }
        return try ScriptRunnerChild.startSuspended(
            configuration.userCommand(user.userID, identity.runId),
            environment: ["PATH": Self.path], workingDirectory: "/", standardInput: input
        )
    }

    private static let path = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// A closed list, with nothing from this process. The script's data comes only this way: its
    /// text is never changed.
    private func environment(temporaryDirectory: String) -> [String: String] {
        var environment = Dictionary(entry.parameters.map { ($0.name, $0.value) }) { first, _ in first }
        environment.merge([
            "BREWMDM_SCRIPT_RUN": identity.runId,
            "FPATH": ScriptRunnerInterpreter.zshFunctionPath,
            "HOME": user?.home ?? "/var/root",
            "LANG": "en_US.UTF-8",
            "LOGNAME": user?.name ?? "root",
            "PATH": Self.path,
            "TMPDIR": temporaryDirectory,
            "USER": user?.name ?? "root",
        ]) { _, fixed in fixed }
        return environment
    }

    private func finish(_ child: ScriptRunnerChild) -> ScriptWorkRunV1? {
        var run = ManagedScriptProcessRun(
            leader: child.processIdentifier, standardOutputRead: child.standardOutputRead,
            standardErrorRead: child.standardErrorRead, outputBytes: Int(entry.outputBytesPerStream),
            scope: .everyUser
        )
        // Uptime stands still while the Mac sleeps.
        let deadline = DispatchTime.now().uptimeNanoseconds + entry.timeoutMilliseconds * 1_000_000
        child.resume()
        let end = run.waitForEnd(hasExpired: { $0 >= deadline }, shouldStop: configuration.shouldStop)
        let (waitStatus, nothingLeft) = run.endEverything()

        // For a user, the process is first launchctl and then the second half. An exit before the
        // script began is theirs, not the script's. The mark is read last, when nothing can set it.
        let mark: ScriptRunnerBeginMark.Reading = user == nil
            ? .begun : ScriptRunnerBeginMark.read(in: runs, runId: identity.runId, owner: configuration.root)
        if mark == .notBegun, nothingLeft {
            // A sign-out, a stop or the time-out can all end the start before the script.
            if userIsGone { return nil }
            if end == .exited {
                Logger(subsystem: "app.brewmdm", category: "script-runner")
                    .error("user-start-failed: \(waitStatus ?? -1, privacy: .public)")
                return identity.result(outcome: Vocabulary.outcomeStartFailed)
            }
        }
        var result = identity.result(outcome: Vocabulary.outcomeInterrupted)
        switch (end, waitStatus) {
        case (.timedOut, _):
            result.outcome = Vocabulary.outcomeTimedOut
        case (.exited, _) where mark != .begun:
            break
        case (.exited, let status?) where status & 0x7f == 0:
            result.outcome = Vocabulary.outcomeExited
            result.exitCode = UInt64((status >> 8) & 0xff)
        case (.exited, let status?):
            result.outcome = Vocabulary.outcomeSignalled
            result.signal = UInt64(status & 0x7f)
        case (.exited, nil), (.stopped, _), (.outputUnavailable, _):
            break
        }
        let output = run.standardOutput.finish()
        let error = run.standardError.finish()
        result.mayStillBeRunning = !nothingLeft
        (result.stdout, result.stdoutTruncated) = (output.text, output.truncated)
        (result.stderr, result.stderrTruncated) = (error.text, error.truncated)
        result.attribute = attribute(result)
        return result
    }

    /// Only a complete success has a value, or the finding that its output was not one.
    private func attribute(_ result: ScriptWorkRunV1) -> ScriptWorkRunAttributeV1? {
        guard let attribute = entry.attribute, result.exitCode == 0, !result.stdoutTruncated, !result.stderrTruncated,
              let type = CustomAttributeValueTypeV1(rawValue: attribute.valueType)
        else { return nil }
        let value: ManagedScriptAttributeValueV1
        switch CustomAttributeOutputParser.parse(result.stdout, as: type) {
        case .boolean(let flag): value = .boolean(flag)
        case .integer(let number): value = .integer(number)
        case .string(let text): value = .string(text)
        case .null:
            return ScriptWorkRunAttributeV1(
                definitionId: attribute.definitionId, unavailableReason: Vocabulary.unavailableReasonUnparseable
            )
        }
        return ScriptWorkRunAttributeV1(
            definitionId: attribute.definitionId, valueType: attribute.valueType, value: value
        )
    }
}
