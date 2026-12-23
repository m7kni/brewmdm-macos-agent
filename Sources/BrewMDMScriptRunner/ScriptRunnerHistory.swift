import BrewMDMManagedScript
import BrewMDMProtocol
import Foundation

/// What this Mac has accepted from one server, and what it has done with it.
struct ScriptRunnerHistory: Codable, Equatable, Sendable {
    static let currentVersion = 1
    /// How long a start is remembered after its entry was last seen. The server can offer one
    /// request in several documents, so its start must outlive each of them.
    private static let memoryMilliseconds: UInt64 = 90 * 24 * 3_600_000
    private static let dayMilliseconds: UInt64 = 24 * 3_600_000

    struct Start: Codable, Equatable, Sendable {
        /// Nil for a request that ended before it could start.
        let startedAt: UInt64?
        /// When the entry was last seen in accepted work, to the day.
        var seenAt: UInt64
    }

    /// A request that has not started yet. The run id is fixed, so a crash cannot report it twice.
    struct Request: Codable, Equatable, Sendable {
        let identity: ScriptRunnerRunIdentity
        let notAfter: UInt64
        let documentExpiresAt: UInt64

        /// A request that ends together with its document can come again in the next one.
        func hasEnded(_ now: UInt64) -> Bool {
            now > notAfter && notAfter < documentExpiresAt
        }
    }

    struct ActiveRun: Codable, Equatable, Sendable {
        let identity: ScriptRunnerRunIdentity
        let startedAt: UInt64
        let bootSession: String
        /// Nil until the process is known. It runs nothing before that is on disk.
        var process: ManagedScriptProcessIdentifier?
    }

    let schemaVersion: Int
    let instanceId: String
    /// No document issued before this is accepted again.
    var issuedAtFloor: UInt64
    /// Names the newest accepted document. Nil in a new history, which accepts only later ones.
    var payloadDigest: String?
    /// Results deleted for room, and run-once ones deleted for age. The runner cannot know which of
    /// them the server already had, so it counts them all.
    var droppedResults: UInt64
    var starts: [String: Start]
    var requests: [String: Request]
    var running: ActiveRun?

    /// A new history starts at the present moment, so a document saved before a reinstall
    /// cannot run again.
    init(instanceId: String, nowMilliseconds: UInt64) {
        schemaVersion = Self.currentVersion
        self.instanceId = instanceId
        issuedAtFloor = nowMilliseconds
        droppedResults = 0
        starts = [:]
        requests = [:]
    }

    func admits(issuedAt: UInt64, digest: String) -> Bool {
        issuedAt > issuedAtFloor || (issuedAt == issuedAtFloor && payloadDigest == digest)
    }

    /// The clock is behind the newest accepted document by more than the protocol allows.
    func clockIsBehind(nowMilliseconds: UInt64) -> Bool {
        issuedAtFloor > nowMilliseconds
            && issuedAtFloor - nowMilliseconds > ScriptWorkLimitsV1.futureSkewMilliseconds
    }

    /// Remembers the requests that wait, forgets the ones the server withdrew, and forgets old starts.
    mutating func note(_ payload: ScriptWorkPayloadV1?, now: UInt64) {
        if let payload {
            var waiting = requests.filter { $0.value.hasEnded(now) }
            for entry in payload.entries {
                if var start = starts[entry.historyKey] {
                    if now > start.seenAt, now - start.seenAt >= Self.dayMilliseconds {
                        start.seenAt = now
                        starts[entry.historyKey] = start
                    }
                } else if !entry.isAssignment {
                    waiting[entry.historyKey] = Request(
                        identity: ScriptRunnerRunIdentity(
                            runId: requests[entry.historyKey]?.identity.runId ?? UUID().uuidString.lowercased(),
                            entry: entry, payload: payload
                        ),
                        notAfter: entry.notAfter, documentExpiresAt: payload.expiresAt
                    )
                }
            }
            requests = waiting
            // Only beside new work: a Mac that was away for a year still knows what it ran.
            starts = starts.filter { now < $0.value.seenAt || now - $0.value.seenAt < Self.memoryMilliseconds }
        }
    }
}

extension ScriptWorkEntryV1 {
    var isAssignment: Bool { trigger == ScriptWorkVocabularyV1.triggerAssignment }

    /// A request runs once. An assignment runs by its script's revision, so a new one is due at once.
    var historyKey: String {
        isAssignment ? "assignment:\(purpose):\(scriptId):\(revision)" : "request:\(entryId)"
    }
}

/// What a result says about its run besides how it went.
struct ScriptRunnerRunIdentity: Codable, Equatable, Sendable {
    let runId: String
    let instanceId: String
    let deviceKeySha256: String
    let issuedAt: UInt64
    let entryId: String
    let scriptId: String
    let revision: UInt64
    let purpose: String
    let trigger: String
    let runAs: String
    let isRecurring: Bool

    init(runId: String, entry: ScriptWorkEntryV1, payload: ScriptWorkPayloadV1) {
        self.runId = runId
        instanceId = payload.instanceId
        deviceKeySha256 = payload.deviceKeySha256
        issuedAt = payload.issuedAt
        entryId = entry.entryId
        scriptId = entry.scriptId
        revision = entry.revision
        purpose = entry.purpose
        trigger = entry.trigger
        runAs = entry.runAs
        isRecurring = entry.schedule.intervalSeconds != nil
    }

    /// A result with no output. The caller adds what else there is to say.
    func result(outcome: String, startedAt: UInt64? = nil, finishedAt: UInt64? = nil) -> ScriptWorkRunV1 {
        ScriptWorkRunV1(
            runId: runId, instanceId: instanceId, deviceKeySha256: deviceKeySha256, issuedAt: issuedAt,
            entryId: entryId, scriptId: scriptId, revision: revision, purpose: purpose, trigger: trigger,
            runAs: runAs, startedAt: startedAt, finishedAt: finishedAt, outcome: outcome,
            mayStillBeRunning: false, stdout: "", stderr: "", stdoutTruncated: false, stderrTruncated: false
        )
    }
}

/// What to do next. The order comes from this Mac's own history, not from the document.
struct ScriptRunnerPlan: Sendable {
    var next: ScriptWorkEntryV1?
    var waiting: [ScriptWorkWaitingV1] = []

    init(_ intake: ScriptRunnerIntake, history: ScriptRunnerHistory, now: UInt64, someoneIsSignedIn: Bool) {
        guard let entries = intake.payload?.entries else { return }
        if intake.clockIsBehind {
            waiting = entries.map {
                ScriptWorkWaitingV1(entryId: $0.entryId, reason: ScriptWorkVocabularyV1.waitingReasonClockBehind)
            }
            return
        }
        let due = entries.filter { Self.isDue($0, history, now) }
        let (ready, blocked) = due.reduce(into: ([ScriptWorkEntryV1](), [ScriptWorkEntryV1]())) { lists, entry in
            if entry.runAs == ScriptWorkVocabularyV1.runAsRoot || someoneIsSignedIn {
                lists.0.append(entry)
            } else {
                lists.1.append(entry)
            }
        }
        waiting = blocked.map {
            ScriptWorkWaitingV1(entryId: $0.entryId, reason: ScriptWorkVocabularyV1.waitingReasonNoSignedInUser)
        }
        // Requests first, the one that ends soonest leading. Then the oldest last start, and a
        // script that never ran before any that did.
        let requests = ready.filter { !$0.isAssignment }
        next = requests.min { ($0.notAfter, $0.entryId) < ($1.notAfter, $1.entryId) }
            ?? ready.min { (Self.lastStart($0, history), $0.entryId) < (Self.lastStart($1, history), $1.entryId) }
    }

    private static func isDue(_ entry: ScriptWorkEntryV1, _ history: ScriptRunnerHistory, _ now: UInt64) -> Bool {
        guard now <= entry.notAfter else { return false }
        guard let start = history.starts[entry.historyKey] else { return true }
        // A start in the future means the clock went back. The document's own life bounds that wait.
        guard entry.isAssignment, let interval = entry.schedule.intervalSeconds, let last = start.startedAt,
              now >= last
        else { return false }
        return now - last >= interval * 1_000
    }

    private static func lastStart(_ entry: ScriptWorkEntryV1, _ history: ScriptRunnerHistory) -> UInt64 {
        history.starts[entry.historyKey]?.startedAt ?? 0
    }
}
