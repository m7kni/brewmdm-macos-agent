import BrewMDMPolicy
import Foundation

/// The closed set of interpreters a policy may name. A policy names one of
/// these; it can never name another executable, path or argument list.
package enum ManagedScriptInterpreter: String, CaseIterable, Sendable {
    case zsh
    case bash
    case python3

    /// Absolute paths in the order they are tried. `/usr/bin/python3` is
    /// deliberately absent: without the Command Line Tools it is a stub that
    /// asks the logged-in user to install them.
    package var executablePaths: [String] {
        switch self {
        case .zsh: ["/bin/zsh"]
        case .bash: ["/bin/bash"]
        case .python3: [
            "/Library/Developer/CommandLineTools/usr/bin/python3",
            "/opt/homebrew/bin/python3",
        ]
        }
    }

    /// Fixed arguments: no user startup files, then the script file. The script
    /// body is never an argument, so it never appears in a process listing.
    package func arguments(scriptPath: String) -> [String] {
        switch self {
        case .zsh: ["-f", scriptPath]
        case .bash: ["--noprofile", "--norc", scriptPath]
        case .python3: ["-I", scriptPath]
        }
    }
}

/// The last recorded start of a script.
package struct ManagedScriptRunRecord: Codable, Equatable, Sendable {
    package let revision: UInt64
    /// Unix seconds.
    package let startedAt: UInt64

    package init(revision: UInt64, startedAt: UInt64) {
        self.revision = revision
        self.startedAt = startedAt
    }
}

/// When a script runs. Both forms are per script revision: publishing a new
/// revision makes the script due again.
package enum ManagedScriptSchedule: Equatable, Sendable {
    case once
    case every(seconds: UInt64)

    package func isDue(revision: UInt64, lastStart: ManagedScriptRunRecord?, now: UInt64) -> Bool {
        guard let lastStart else { return true }
        if lastStart.revision < revision { return true }
        switch self {
        case .once:
            return false
        case .every(let seconds):
            // A clock that moved backwards must not hold a script off until
            // it catches up, so it counts as due and is recorded again.
            return now < lastStart.startedAt || now - lastStart.startedAt >= seconds
        }
    }
}

package struct ManagedScript: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    package let identity: String
    package let revision: UInt64
    package let interpreter: ManagedScriptInterpreter
    package let schedule: ManagedScriptSchedule
    package let body: String

    package init(
        identity: String,
        revision: UInt64,
        interpreter: ManagedScriptInterpreter,
        schedule: ManagedScriptSchedule,
        body: String
    ) {
        self.identity = identity
        self.revision = revision
        self.interpreter = interpreter
        self.schedule = schedule
        self.body = body
    }

    // The body may hold a secret, so it never reaches a log by description.
    package var description: String { "ManagedScript(\(identity) revision \(revision))" }
    package var debugDescription: String { description }
    package var customMirror: Mirror {
        Mirror(self, children: ["identity": identity, "revision": revision], displayStyle: .struct)
    }
}

/// The bounds one run obeys. There are no defaults: the numbers come from the
/// protocol's limits manifest, and nothing else may supply them.
package struct ManagedScriptLimits: Equatable, Sendable {
    package let bodyBytes: Int
    /// Applied to standard output and standard error separately.
    package let outputBytes: Int
    package let timeoutSeconds: UInt64

    package init?(bodyBytes: Int, outputBytes: Int, timeoutSeconds: UInt64) {
        guard bodyBytes > 0, outputBytes > 0, timeoutSeconds > 0 else { return nil }
        self.bodyBytes = bodyBytes
        self.outputBytes = outputBytes
        self.timeoutSeconds = timeoutSeconds
    }
}

/// Why a script was not launched.
package enum ManagedScriptRefusal: String, Equatable, Sendable {
    case runningAsRoot = "running-as-root"
    case bodyRejected = "body-rejected"
    case interpreterUnavailable = "interpreter-unavailable"
    case workspaceUnavailable = "workspace-unavailable"
    case launchFailed = "launch-failed"
}

package enum ManagedScriptOutcome: Equatable, Sendable {
    case refused(ManagedScriptRefusal)
    case exited(status: Int32)
    case signalled(signal: Int32)
    case timedOut
    case cancelled
    /// The script was launched but its output could not be read.
    case outputUnavailable
}

package struct ManagedScriptOutput: Equatable, Sendable {
    package let text: String
    package let truncated: Bool

    package static let empty = ManagedScriptOutput(text: "", truncated: false)

    package init(text: String, truncated: Bool) {
        self.text = text
        self.truncated = truncated
    }
}

package struct ManagedScriptResult: Equatable, Sendable {
    package let identity: String
    package let revision: UInt64
    package let outcome: ManagedScriptOutcome
    package let standardOutput: ManagedScriptOutput
    package let standardError: ManagedScriptOutput
    package let durationMilliseconds: UInt64

    package init(
        script: ManagedScript,
        outcome: ManagedScriptOutcome,
        standardOutput: ManagedScriptOutput = .empty,
        standardError: ManagedScriptOutput = .empty,
        durationMilliseconds: UInt64 = 0
    ) {
        identity = script.identity
        revision = script.revision
        self.outcome = outcome
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.durationMilliseconds = durationMilliseconds
    }
}

package protocol ManagedScriptRunning: Sendable {
    func run(_ script: ManagedScript) async -> ManagedScriptResult
}

/// Reads the scripts the verified policy carries. The effective policy has no
/// script field yet, so nothing in production implements this.
package protocol ManagedScriptAuthorityReading: Sendable {
    func scripts(in policy: PolicyEnforcementContext) throws -> [ManagedScript]
}
