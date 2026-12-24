import BrewMDMManagedScript
import BrewMDMProtocol
import Darwin
import Foundation
import os

/// What a reset did, for the administrator who asked for it.
enum ScriptRunnerResetReport: Equatable, Sendable {
    case noHistory
    case historyRemoved
    case unusableHistoryRemoved

    var message: String {
        switch self {
        case .noHistory:
            "Removed the server key. There was no history of script runs."
        case .historyRemoved:
            "Removed the server key and the history of script runs. Finished results stay. "
                + "Scripts that repeat run again at the next check. "
                + "Any other script may run again if the server does not have its result."
        case .unusableHistoryRemoved:
            "Removed the server key and a history of script runs that could not be used. Finished results stay. "
                + "This Mac no longer knows what it ran, so scripts may run again. "
                + "If a script was running when the job last stopped, it may still run and has no result."
        }
    }
}

/// One start of the job, holding its lock. It checks the work, runs what is due, one script at a
/// time, and reports its own state.
struct ScriptRunnerPass: Sendable {
    private typealias Vocabulary = ScriptWorkVocabularyV1

    /// Another pass ends or is running a script. Waiting longer would only queue starts.
    static let lockWaitSeconds: Double = 10
    private static let logger = Logger(subsystem: "app.brewmdm", category: "script-runner")

    let configuration: ScriptRunnerConfiguration
    let state: ScriptRunnerState
    let results: ScriptRunnerResults
    let runs: ScriptRunnerDirectory
    private let lock: ScriptRunnerLock

    /// Nil when another process kept the lock for the whole wait. A nil wait has no end.
    static func begin(
        _ configuration: ScriptRunnerConfiguration, waitingAtMost seconds: Double? = lockWaitSeconds
    ) throws -> ScriptRunnerPass? {
        let directory = try stateDirectory(configuration)
        guard let lock = ScriptRunnerLock.acquire(in: directory, waitingAtMost: seconds) else { return nil }
        let resultsOwner = ScriptRunnerOwner(
            userID: configuration.root.userID, groupID: configuration.serviceAccount.groupID
        )
        return ScriptRunnerPass(
            configuration: configuration,
            // Closed to everyone else, so nobody can even name what is in it.
            state: ScriptRunnerState(
                directory: try directory.child(ScriptRunnerPaths.recordsDirectory, owner: configuration.root, mode: 0o700),
                owner: configuration.root
            ),
            results: ScriptRunnerResults(
                directory: try directory.child(ScriptRunnerPaths.resultsDirectory, owner: resultsOwner, mode: 0o750),
                owner: resultsOwner
            ),
            runs: try directory.child(ScriptRunnerPaths.runsDirectory, owner: configuration.root, mode: 0o711),
            lock: lock
        )
    }

    /// Other accounts may pass through it to the results or their own run, and may not list it.
    static func stateDirectory(_ configuration: ScriptRunnerConfiguration) throws -> ScriptRunnerDirectory {
        try ScriptRunnerDirectory.opened(path: configuration.stateDirectory, owner: configuration.root, mode: 0o711)
    }

    func run() async throws {
        // Nothing else mentions the lock, so without this the compiler may let it go early.
        defer { withExtendedLifetime(lock) {} }
        // The daemon takes the work away before it looks for this file, and the job makes the file
        // before it reads the work. So the daemon sees this pass, or the pass finds no work.
        try results.directory.mark(ScriptRunnerPaths.passFileName)
        // It stays if this fails: something of an earlier pass may still run.
        try recover()
        defer { try? results.directory.remove(ScriptRunnerPaths.passFileName) }
        while !configuration.shouldStop() {
            // Read again before every script, so a withdrawal counts at once.
            let intake = try await ScriptRunnerIntakeReader(configuration: configuration, state: state).read()
            guard let accepted = intake.history else { return try report(intake) }
            let history = try settle(intake, accepted)
            let user = configuration.signedInUser()
            let plan = ScriptRunnerPlan(
                intake, history: history, now: configuration.nowMilliseconds(), someoneIsSignedIn: user != nil
            )
            try report(intake, history: history, waiting: plan.waiting)
            guard let entry = plan.next, let payload = intake.payload else { return }
            // The run stays with this user, even if the screen changes hands.
            try start(entry, payload, history, as: entry.runAs == Vocabulary.runAsRoot ? nil : user)
        }
    }

    /// Forgets the server and everything accepted from it. Finished results stay. The next start
    /// makes a new record, and a new history whose floor is that moment. A history that cannot be
    /// used does not stop this, because then there may be no other way out. The answer says so.
    func resetTrust() throws -> ScriptRunnerResetReport {
        defer { withExtendedLifetime(lock) {} }
        let history = try? loadHistory()
        try recover(from: history)
        try state.remove(ScriptRunnerPaths.history)
        try state.remove(ScriptRunnerPaths.trust)
        switch history {
        case .absent: return .noHistory
        case .value: return .historyRemoved
        case .unreadable, .unknownVersion, nil:
            Self.logger.error("reset-trust: removed a history that could not be used")
            return .unusableHistoryRemoved
        }
    }

    // MARK: - After a crash

    /// Ends what an earlier start left behind and reports it once.
    func recover() throws {
        try recover(from: loadHistory())
    }

    private func loadHistory() throws -> ScriptRunnerStateReading<ScriptRunnerHistory> {
        try state.load(
            ScriptRunnerPaths.history, as: ScriptRunnerHistory.self, version: ScriptRunnerHistory.currentVersion
        )
    }

    private func recover(from reading: ScriptRunnerStateReading<ScriptRunnerHistory>?) throws {
        if case .value(var history)? = reading, let active = history.running {
            // With a result on disk the script and all it started had already been ended.
            if try !results.contains(runId: active.identity.runId) {
                let mayStillBeRunning = endLeftover(active)
                let now = configuration.nowMilliseconds()
                var run = active.identity.result(
                    outcome: Vocabulary.outcomeInterrupted, startedAt: active.startedAt, finishedAt: max(now, active.startedAt)
                )
                run.mayStillBeRunning = mayStillBeRunning
                try results.save(run, isRecurring: active.identity.isRecurring, now: now)
            }
            history.running = nil
            try state.save(history, as: ScriptRunnerPaths.history)
        }
        for leftover in ManagedScriptDirectory.entries(of: runs.descriptor) ?? [] { removeRun(leftover) }
    }

    /// True when something of the run could still be alive.
    private func endLeftover(_ active: ScriptRunnerHistory.ActiveRun) -> Bool {
        // Nothing outlives a restart of the Mac.
        guard active.bootSession == configuration.bootSession else { return false }
        // A number that now names another process gets no signal.
        guard let process = active.process, ManagedScriptProcessIdentifier.current(process.processIdentifier) == process
        else { return true }
        var tree = ManagedScriptProcessTree(found: process, scope: .everyUser)
        return !tree.end { usleep(20_000) }
    }

    /// The directory is walked by descriptor and no link is followed. The next start tries again.
    @discardableResult
    private func removeRun(_ name: String) -> Bool {
        let isGone = ManagedScriptDirectory.remove(name, from: runs.descriptor, repairsPermissions: false)
        if !isGone { Self.logger.error("run-directory-removal-failed") }
        return isGone
    }

    // MARK: - Between scripts

    /// Brings the records up to date with the newest work and reports the requests that ended.
    private func settle(
        _ intake: ScriptRunnerIntake, _ accepted: ScriptRunnerHistory
    ) throws -> ScriptRunnerHistory {
        let now = configuration.nowMilliseconds()
        var history = accepted
        // Under a clock that is behind, everything waits and no time is corrected to it.
        history.note(intake.clockIsBehind ? nil : intake.payload, now: now)
        for (key, request) in history.requests where request.hasEnded(now) {
            if try !results.contains(runId: request.identity.runId) {
                try results.save(
                    request.identity.result(outcome: Vocabulary.outcomeNotStarted),
                    isRecurring: request.identity.isRecurring, now: now
                )
            }
            history.starts[key] = ScriptRunnerHistory.Start(startedAt: nil, seenAt: now)
            history.requests[key] = nil
        }
        history.droppedResults += try results.prune(now: now)
        if history != accepted { try state.save(history, as: ScriptRunnerPaths.history) }
        return history
    }

    // MARK: - One script

    private func start(
        _ entry: ScriptWorkEntryV1, _ payload: ScriptWorkPayloadV1, _ planned: ScriptRunnerHistory,
        as user: ScriptRunnerUser?
    ) throws {
        let startedAt = configuration.nowMilliseconds()
        guard startedAt <= entry.notAfter, startedAt < payload.expiresAt else { return }
        var history = planned
        let identity = ScriptRunnerRunIdentity(
            runId: history.requests[entry.historyKey]?.identity.runId ?? UUID().uuidString.lowercased(),
            entry: entry, payload: payload
        )
        history.requests[entry.historyKey] = nil
        history.starts[entry.historyKey] = ScriptRunnerHistory.Start(startedAt: startedAt, seenAt: startedAt)
        history.running = ScriptRunnerHistory.ActiveRun(
            identity: identity, startedAt: startedAt, bootSession: configuration.bootSession
        )
        // The start is on disk before anything runs. A failure here means the script does not run.
        try state.save(history, as: ScriptRunnerPaths.history)

        // The advisory lock dies with this process, even if cleanup never runs.
        // Display failures must not change admission or the durable run record.
        var activity: Int32?
        defer {
            if let activity {
                try? results.directory.remove("running.v1")
                _ = Darwin.close(activity)
            }
        }
        let ended = ScriptRunnerRun(
            configuration: configuration, runs: runs, entry: entry, identity: identity, user: user
        ).execute { process in
            history.running?.process = process
            try state.save(history, as: ScriptRunnerPaths.history)
            let marker = Darwin.openat(
                results.directory.descriptor, "running.v1",
                O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK, 0o640
            )
            if marker >= 0 { activity = marker }
        }
        // The script is gone with the directory, so this start can never run it. Only then does the
        // entry wait again as if it had not been chosen. A crash before the save leaves it spent.
        if ended == nil, removeRun(identity.runId) {
            Self.logger.notice("user-signed-out-before-start")
            return try state.save(planned, as: ScriptRunnerPaths.history)
        }
        var run = ended ?? identity.result(outcome: Vocabulary.outcomeStartFailed)
        run.startedAt = startedAt
        let finishedAt = max(configuration.nowMilliseconds(), startedAt)
        run.finishedAt = finishedAt
        try results.save(run, isRecurring: identity.isRecurring, now: finishedAt)
        history.running = nil
        try state.save(history, as: ScriptRunnerPaths.history)
        removeRun(identity.runId)
    }

    // MARK: - Status

    private func report(
        _ intake: ScriptRunnerIntake, history: ScriptRunnerHistory? = nil, waiting: [ScriptWorkWaitingV1] = []
    ) throws {
        let key = intake.key
        let status = try ScriptWorkProtocolV1.encodeStatus(ScriptWorkStatusV1(
            runnerVersion: configuration.runnerVersion,
            trustState: intake.trustState,
            keyEpoch: key?.root.signingKeyEpoch,
            keyFingerprint: try key.map { try EffectivePolicyProtocolV2.keyFingerprint($0.root.publicKey) },
            pinned: key?.pinned,
            issuedAtFloor: history?.issuedAtFloor ?? 0,
            waiting: Array(waiting.prefix(Int(ScriptWorkLimitsV1.waitingEntries))),
            droppedResults: history?.droppedResults ?? 0,
            lastRefusal: intake.lastRefusal
        ))
        // The daemon sends the file when it changes, so an unchanged one stays as it is.
        let current = try? results.directory.read(
            ScriptRunnerPaths.statusFileName, maximumBytes: Int(ScriptWorkLimitsV1.statusBytes),
            owner: configuration.root.userID
        )
        guard current != status else { return }
        try results.directory.replace(ScriptRunnerPaths.status, with: status, owner: results.owner, mode: 0o640)
    }
}
