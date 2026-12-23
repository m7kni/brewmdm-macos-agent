import BrewMDMProtocol
import Darwin
import Foundation

/// One start of the job, holding its lock. It checks the work and reports its own state.
struct ScriptRunnerPass: Sendable {
    /// Another pass ends or is running a script. Waiting longer would only queue starts.
    static let lockWaitSeconds: Double = 10

    let configuration: ScriptRunnerConfiguration
    let state: ScriptRunnerState
    let results: ScriptRunnerDirectory
    private let lock: ScriptRunnerLock

    /// Nil when another process kept the lock for the whole wait. A nil wait has no end.
    static func begin(
        _ configuration: ScriptRunnerConfiguration, waitingAtMost seconds: Double? = lockWaitSeconds
    ) throws -> ScriptRunnerPass? {
        let directory = try stateDirectory(configuration)
        guard let lock = ScriptRunnerLock.acquire(in: directory, waitingAtMost: seconds) else { return nil }
        return ScriptRunnerPass(
            configuration: configuration,
            state: ScriptRunnerState(directory: directory, owner: configuration.root),
            results: try directory.child(
                ScriptRunnerPaths.resultsDirectory, owner: configuration.resultsOwner, mode: 0o750
            ),
            lock: lock
        )
    }

    /// Other accounts may pass through it to their own run, and may not list it.
    static func stateDirectory(_ configuration: ScriptRunnerConfiguration) throws -> ScriptRunnerDirectory {
        try ScriptRunnerDirectory.opened(path: configuration.stateDirectory, owner: configuration.root, mode: 0o711)
    }

    func run() async throws {
        let intake = try await ScriptRunnerIntakeReader(configuration: configuration, state: state).read()
        try report(intake)
    }

    /// Forgets the server and everything accepted from it. Finished results stay. The next start
    /// makes a new record, and a new history whose floor is that moment.
    func resetTrust() throws {
        try state.remove(ScriptRunnerPaths.history)
        try state.remove(ScriptRunnerPaths.trust)
    }

    private func report(_ intake: ScriptRunnerIntake) throws {
        var waiting: [ScriptWorkWaitingV1] = []
        if intake.clockIsBehind {
            waiting = (intake.payload?.entries ?? []).map {
                ScriptWorkWaitingV1(entryId: $0.entryId, reason: ScriptWorkVocabularyV1.waitingReasonClockBehind)
            }
        }
        let status = try ScriptWorkProtocolV1.encodeStatus(ScriptWorkStatusV1(
            runnerVersion: configuration.runnerVersion,
            trustState: intake.trustState,
            issuedAtFloor: intake.history?.issuedAtFloor ?? 0,
            waiting: Array(waiting.prefix(Int(ScriptWorkLimitsV1.waitingEntries))),
            droppedResults: 0,
            lastRefusal: intake.lastRefusal
        ))
        // The daemon sends the file when it changes, so an unchanged one stays as it is.
        let current = try? results.read(
            ScriptRunnerPaths.statusFileName, maximumBytes: Int(ScriptWorkLimitsV1.statusBytes),
            owner: configuration.root.userID
        )
        guard current != status else { return }
        try results.replace(ScriptRunnerPaths.status, with: status, owner: configuration.resultsOwner, mode: 0o640)
    }
}

extension ScriptRunnerConfiguration {
    /// Root writes the results. The service account's group may read them and change nothing.
    var resultsOwner: ScriptRunnerOwner {
        ScriptRunnerOwner(userID: root.userID, groupID: serviceAccount.groupID)
    }
}
