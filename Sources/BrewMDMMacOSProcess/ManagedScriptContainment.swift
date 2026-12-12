import BrewMDMPolicy
import Darwin
import Foundation

/// Which script revision last started, by script identity. A start is recorded
/// durably before launch, so an interrupted run is never repeated by itself.
package protocol ManagedScriptRunLedger: Sendable {
    func records() throws -> [String: ManagedScriptRunRecord]
    /// `current` names the scripts the policy carries. A withdrawn script's
    /// record is kept for a while, so its return does not repeat a run-once
    /// script, but the number kept is bounded.
    func recordStart(of identity: String, _ record: ManagedScriptRunRecord, current: Set<String>) throws
}

/// A script whose start is recorded, and the start time recorded for it.
struct ManagedScriptStart: Sendable {
    let script: ManagedScript
    /// Unix seconds.
    let startedAt: UInt64
}

/// What one coordinator step needs to pick and run a due script.
package struct ManagedScriptRunPlan: Sendable {
    let authority: any ManagedScriptAuthorityReading
    let ledger: any ManagedScriptRunLedger
    let runner: any ManagedScriptRunning
    let now: @Sendable () -> UInt64

    package init(
        authority: any ManagedScriptAuthorityReading,
        ledger: any ManagedScriptRunLedger,
        runner: any ManagedScriptRunning,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.authority = authority
        self.ledger = ledger
        self.runner = runner
        self.now = now
    }

    /// The first due script of this policy, with its start already recorded.
    func startNext(in policy: PolicyEnforcementContext, excluding attempted: Set<String>) throws -> ManagedScriptStart? {
        let records = try ledger.records()
        let startedAt = now()
        let scripts = try authority.scripts(in: policy)
        let candidate = scripts.first { script in
            !attempted.contains(script.identity) && script.schedule.isDue(
                revision: script.revision, lastStart: records[script.identity], now: startedAt
            )
        }
        guard let candidate else { return nil }
        try ledger.recordStart(
            of: candidate.identity,
            ManagedScriptRunRecord(revision: candidate.revision, startedAt: startedAt),
            current: Set(scripts.map(\.identity))
        )
        return ManagedScriptStart(script: candidate, startedAt: startedAt)
    }
}

/// Runs the due scripts of the current verified policy through the containment
/// coordinator. Each run takes the cross-process containment lease and reads
/// the policy again, so a script withdrawn between two runs does not start.
package struct ManagedScriptContainmentAdapter: Sendable {
    private let invocationGate: any HomebrewContainmentInvocationGating
    private let coordinator: HomebrewContainmentCoordinator
    private let plan: ManagedScriptRunPlan

    package init(
        invocationGate: any HomebrewContainmentInvocationGating,
        coordinator: HomebrewContainmentCoordinator,
        plan: ManagedScriptRunPlan
    ) {
        self.invocationGate = invocationGate
        self.coordinator = coordinator
        self.plan = plan
    }

    /// Runs each due script at most once and hands over each result as it ends,
    /// so a later failure cannot lose an earlier result.
    package func runDueScripts(report: @Sendable (ManagedScriptRun) async -> Void) async throws {
        var attempted: Set<String> = []
        while !Task.isCancelled {
            guard let run = try await runNext(excluding: attempted) else { return }
            attempted.insert(run.identity)
            await report(run)
        }
    }

    private func runNext(excluding attempted: Set<String>) async throws -> ManagedScriptRun? {
        let lease = try invocationGate.acquire()
        defer { lease.release() }
        return try await coordinator.executeNextManagedScript(plan, excluding: attempted)
    }
}

/// The run ledger in the service-account home. The replacement is fully synced
/// before rename, so a crash leaves either the prior complete ledger or the
/// successor. A ledger that cannot be read or written stops every script.
package final class DarwinManagedScriptRunLedger: ManagedScriptRunLedger, @unchecked Sendable {
    private static let recordName = "managed-script-runs.v1.json"
    private static let temporaryName = ".managed-script-runs.v1.json.tmp"
    /// A local file cap, not a protocol bound.
    private static let maximumBytes = 1024 * 1024
    /// Withdrawn scripts whose last start is remembered, newest first. A local
    /// bound, not a protocol bound.
    static let withdrawnRecordsKept = 256
    private let directory: String
    private let lock = NSLock()

    package init(directory: String) {
        self.directory = directory
    }

    package func records() throws -> [String: ManagedScriptRunRecord] {
        try lock.withLock { try read() }
    }

    package func recordStart(
        of identity: String, _ record: ManagedScriptRunRecord, current: Set<String>
    ) throws {
        try lock.withLock {
            var records = try read()
            records[identity] = record
            let withdrawn = records
                .filter { $0.key != identity && !current.contains($0.key) }
                .sorted { ($0.value.startedAt, $0.key) > ($1.value.startedAt, $1.key) }
            for expired in withdrawn.dropFirst(Self.withdrawnRecordsKept) { records[expired.key] = nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(records)
            guard bytes.count <= Self.maximumBytes else { throw DarwinManagedScriptRunLedgerError.persistenceFailure }
            try persist(bytes)
        }
    }

    private func read() throws -> [String: ManagedScriptRunRecord] {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw DarwinManagedScriptRunLedgerError.unreadable }
        defer { _ = close(directoryFD) }
        let fileFD = openat(directoryFD, Self.recordName, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fileFD < 0 {
            if errno == ENOENT { return [:] }
            throw DarwinManagedScriptRunLedgerError.unreadable
        }
        defer { _ = close(fileFD) }
        var status = stat()
        guard fstat(fileFD, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid(), (status.st_mode & 0o7777) == S_IRUSR | S_IWUSR,
              status.st_size > 0, status.st_size <= Self.maximumBytes
        else { throw DarwinManagedScriptRunLedgerError.unreadable }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fileFD, &buffer, buffer.count)
            guard count >= 0 else { throw DarwinManagedScriptRunLedgerError.unreadable }
            if count == 0 { break }
            guard bytes.count <= Self.maximumBytes - count else { throw DarwinManagedScriptRunLedgerError.unreadable }
            bytes.append(buffer, count: count)
        }
        do {
            return try JSONDecoder().decode([String: ManagedScriptRunRecord].self, from: bytes)
        } catch {
            throw DarwinManagedScriptRunLedgerError.unreadable
        }
    }

    private func persist(_ bytes: Data) throws {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw DarwinManagedScriptRunLedgerError.persistenceFailure }
        defer { _ = close(directoryFD) }
        _ = unlinkat(directoryFD, Self.temporaryName, 0)
        let fileFD = openat(
            directoryFD, Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard fileFD >= 0 else { throw DarwinManagedScriptRunLedgerError.persistenceFailure }
        var published = false
        defer {
            _ = close(fileFD)
            if !published { _ = unlinkat(directoryFD, Self.temporaryName, 0) }
        }
        guard fchmod(fileFD, S_IRUSR | S_IWUSR) == 0 else {
            throw DarwinManagedScriptRunLedgerError.persistenceFailure
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fileFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw DarwinManagedScriptRunLedgerError.persistenceFailure }
                offset += written
            }
        }
        guard fsync(fileFD) == 0,
              renameat(directoryFD, Self.temporaryName, directoryFD, Self.recordName) == 0
        else { throw DarwinManagedScriptRunLedgerError.persistenceFailure }
        published = true
        // The start must be durable before the script launches.
        guard fsync(directoryFD) == 0 else { throw DarwinManagedScriptRunLedgerError.persistenceFailure }
    }
}

package enum DarwinManagedScriptRunLedgerError: Error, Equatable, Sendable {
    case unreadable
    case persistenceFailure
}
