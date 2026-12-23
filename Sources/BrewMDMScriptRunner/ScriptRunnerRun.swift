import BrewMDMManagedScript
import BrewMDMProtocol
import Dispatch
import Foundation

/// Runs one script as root and says how it went.
struct ScriptRunnerRun {
    private typealias V = ScriptWorkVocabularyV1

    private static let scriptFileName = "script"
    private static let temporaryDirectoryName = "tmp"

    let configuration: ScriptRunnerConfiguration
    let runs: ScriptRunnerDirectory
    let entry: ScriptWorkEntryV1
    let identity: ScriptRunnerRunIdentity

    /// `record` writes down the process. The script is let go only when that worked. The caller
    /// adds the times and removes the run's directory.
    func execute(record: (ManagedScriptProcessIdentifier) throws -> Void) -> ScriptWorkRunV1 {
        guard let interpreter = ScriptRunnerInterpreter.find(
            entry.interpreter, shellStartupFile: configuration.shellStartupFile, owner: configuration.root
        ) else { return identity.result(outcome: V.outcomeInterpreterUnavailable) }
        guard let child = try? prepare(interpreter) else { return identity.result(outcome: V.outcomeStartFailed) }
        do {
            guard let process = ManagedScriptProcessIdentifier.current(child.processIdentifier) else {
                throw ScriptRunnerFileError.unavailable
            }
            try record(process)
        } catch {
            child.abandon()
            return identity.result(outcome: V.outcomeStartFailed)
        }
        return finish(child)
    }

    /// Everything is made new, through the open directory, before anything can run.
    private func prepare(_ interpreter: ScriptRunnerInterpreter) throws -> ScriptRunnerChild {
        let directory = try runs.newChild(identity.runId, owner: configuration.root, mode: 0o700)
        try directory.create(
            Self.scriptFileName, with: Data(entry.body.utf8), owner: configuration.root, mode: 0o400
        )
        _ = try directory.newChild(Self.temporaryDirectoryName, owner: configuration.root, mode: 0o700)
        let path = [configuration.stateDirectory, ScriptRunnerPaths.runsDirectory, identity.runId]
            .joined(separator: "/")
        let temporary = path + "/" + Self.temporaryDirectoryName
        return try ScriptRunnerChild.startSuspended(
            [interpreter.path] + interpreter.arguments + [path + "/" + Self.scriptFileName],
            environment: environment(temporaryDirectory: temporary), workingDirectory: temporary
        )
    }

    /// A closed list, with nothing from this process. The script's data comes only this way: its
    /// text is never changed.
    private func environment(temporaryDirectory: String) -> [String: String] {
        var environment = Dictionary(entry.parameters.map { ($0.name, $0.value) }) { first, _ in first }
        environment.merge([
            "BREWMDM_SCRIPT_RUN": identity.runId,
            "HOME": "/var/root",
            "LANG": "en_US.UTF-8",
            "LOGNAME": "root",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": temporaryDirectory,
            "USER": "root",
        ]) { _, fixed in fixed }
        return environment
    }

    private func finish(_ child: ScriptRunnerChild) -> ScriptWorkRunV1 {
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

        var result = identity.result(outcome: V.outcomeInterrupted)
        switch (end, waitStatus) {
        case (.timedOut, _):
            result.outcome = V.outcomeTimedOut
        case (.exited, let status?) where status & 0x7f == 0:
            result.outcome = V.outcomeExited
            result.exitCode = UInt64((status >> 8) & 0xff)
        case (.exited, let status?):
            result.outcome = V.outcomeSignalled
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
                definitionId: attribute.definitionId, unavailableReason: V.unavailableReasonUnparseable
            )
        }
        return ScriptWorkRunAttributeV1(
            definitionId: attribute.definitionId, valueType: attribute.valueType, value: value
        )
    }
}
