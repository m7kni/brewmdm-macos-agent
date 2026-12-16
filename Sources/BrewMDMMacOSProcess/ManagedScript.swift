import BrewMDMPolicy
import BrewMDMProtocol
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
        guard lastStart.revision == revision else { return lastStart.revision < revision }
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

/// The account a script runs as, exactly as its signed policy entry names it.
/// Nothing fills one in when it is missing or changes it after verification.
package enum ManagedScriptExecutionContext: String, CaseIterable, Sendable {
    /// A root request can be decoded but the agent never fulfils it.
    case coordinatorRoot = "coordinator-root"
    /// An interactive-user request can be decoded but the agent never fulfils it.
    case signedInUser = "signed-in-user"
    /// The agent's non-root service account. Attribute scripts only.
    case daemonNonRoot = "daemon-non-root"

    /// Checks the wire pairing, not whether this agent can run in that context.
    package func isAllowed(for purpose: ManagedScriptPurpose) -> Bool {
        switch (self, purpose) {
        case (.coordinatorRoot, .admin), (.signedInUser, .admin), (.daemonNonRoot, .attribute): true
        default: false
        }
    }
}

/// The custom attribute an attribute script supplies, and its signed type.
package struct ManagedScriptAttributeBinding: Equatable, Sendable {
    package let definitionId: String
    package let valueType: CustomAttributeValueTypeV1

    package init(definitionId: String, valueType: CustomAttributeValueTypeV1) {
        self.definitionId = definitionId
        self.valueType = valueType
    }
}

package enum ManagedScriptPurpose: Equatable, Sendable {
    case admin
    case attribute(ManagedScriptAttributeBinding)

    /// The protocol's name for the purpose.
    package var wireValue: String {
        switch self {
        case .admin: "admin"
        case .attribute: "attribute"
        }
    }
}

/// The bounds the signed policy entry sets for each run of one script revision.
/// The decoder has already held them to the limits manifest.
package struct ManagedScriptRunLimits: Equatable, Sendable {
    package let timeoutMilliseconds: UInt64
    /// Applied to standard output and standard error separately, in UTF-8 bytes.
    package let outputBytesPerStream: Int

    package init(timeoutMilliseconds: UInt64, outputBytesPerStream: Int) {
        self.timeoutMilliseconds = timeoutMilliseconds
        self.outputBytesPerStream = outputBytesPerStream
    }
}

package struct ManagedScript: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    package let identity: String
    package let revision: UInt64
    package let purpose: ManagedScriptPurpose
    package let interpreter: ManagedScriptInterpreter
    package let executionContext: ManagedScriptExecutionContext
    package let schedule: ManagedScriptSchedule
    package let runLimits: ManagedScriptRunLimits
    package let body: String

    package init(
        identity: String,
        revision: UInt64,
        purpose: ManagedScriptPurpose,
        interpreter: ManagedScriptInterpreter,
        executionContext: ManagedScriptExecutionContext,
        schedule: ManagedScriptSchedule,
        runLimits: ManagedScriptRunLimits,
        body: String
    ) {
        self.identity = identity
        self.revision = revision
        self.purpose = purpose
        self.interpreter = interpreter
        self.executionContext = executionContext
        self.schedule = schedule
        self.runLimits = runLimits
        self.body = body
    }

    /// The only supported local context. Never substitute it for a different signed context.
    var permitsServiceAccountExecution: Bool {
        executionContext == .daemonNonRoot && executionContext.isAllowed(for: purpose)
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
    /// The signed execution context is one this coordinator cannot provide. The
    /// script is never run in another context instead.
    case contextUnavailable = "context-unavailable"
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
    package let purpose: ManagedScriptPurpose
    /// The signed per-stream bound of the run, which the result record holds
    /// each masked stream to.
    package let outputBytesPerStream: Int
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
        purpose = script.purpose
        outputBytesPerStream = script.runLimits.outputBytesPerStream
        self.outcome = outcome
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.durationMilliseconds = durationMilliseconds
    }
}

/// What a run is bound to: the verified enrolment, the exact policy revision it
/// started under, and the run's own identity, which a resent result keeps.
package struct ManagedScriptRunBinding: Equatable, Sendable {
    package let instanceId: String
    package let deviceId: String
    package let effectiveRevision: UInt64
    package let runId: String
    /// Unix seconds: the start recorded in the ledger before launch.
    package let startedAt: UInt64

    package init(instanceId: String, deviceId: String, effectiveRevision: UInt64, runId: String, startedAt: UInt64) {
        self.instanceId = instanceId
        self.deviceId = deviceId
        self.effectiveRevision = effectiveRevision
        self.runId = runId
        self.startedAt = startedAt
    }
}

/// One coordinator step's run of one script, with what it is bound to.
package struct ManagedScriptRun: Equatable, Sendable {
    package let binding: ManagedScriptRunBinding
    package let result: ManagedScriptResult

    package init(binding: ManagedScriptRunBinding, result: ManagedScriptResult) {
        self.binding = binding
        self.result = result
    }

    package var identity: String { result.identity }
}

package protocol ManagedScriptRunning: Sendable {
    func run(_ script: ManagedScript) async -> ManagedScriptResult
}

/// Reads the scripts the verified policy carries. `ManagedScriptPolicyEntries`
/// decodes the signed list; nothing in production implements this until the
/// agent accepts an effective policy that can carry one.
package protocol ManagedScriptAuthorityReading: Sendable {
    func scripts(in policy: PolicyEnforcementContext) throws -> [ManagedScript]
}
