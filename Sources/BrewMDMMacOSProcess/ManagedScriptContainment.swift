import BrewMDMPolicy
import BrewMDMProtocol
import Darwin
import Foundation

/// Which script revision last started, by script identity. A start is recorded
/// durably before launch, so an interrupted run is never repeated by itself.
package protocol ManagedScriptRunLedger: Sendable {
    func records() throws -> [String: ManagedScriptRunRecord]
    /// Withdrawal does not revoke the revision high-water mark. Refuse new
    /// starts rather than discard history if storage is exhausted.
    func recordStart(of identity: String, _ record: ManagedScriptRunRecord, current: Set<String>) throws
}

/// A script whose start is recorded, and the start time recorded for it.
struct ManagedScriptStart: Sendable {
    let script: ManagedScript
    /// Unix seconds.
    let startedAt: UInt64
}

/// A snapshot-only provider cannot serialise admission with publication.
package protocol ScriptAdmissionProviding: HomebrewPolicyEnforcementContextProviding {
    func withAcceptedHead<Result: Sendable>(
        _ decide: @Sendable (PolicyEnforcementContext) throws -> Result
    ) async throws -> Result
}

package struct ManagedScriptPolicyProvider<Store: PolicyTrustStore>: HomebrewPolicyEnforcementContextProviding {
    private let manager: PolicyTrustManager<Store>
    private let authority: PolicyBootstrapAuthority

    package init(store: Store, authority: PolicyBootstrapAuthority) {
        manager = PolicyTrustManager(store: store)
        self.authority = authority
    }

    package func enforcementContext() async throws -> PolicyEnforcementContext {
        try await manager.enforcementContext(authority: authority)
    }
}

extension ManagedScriptPolicyProvider: ScriptAdmissionProviding {
    package func withAcceptedHead<Result: Sendable>(
        _ decide: @Sendable (PolicyEnforcementContext) throws -> Result
    ) async throws -> Result {
        try await manager.withEnforcementContext(authority: authority, decide)
    }
}

/// What one coordinator step needs to pick and run a due script.
package struct ManagedScriptRunPlan: Sendable {
    /// Online passes use the policy fetched before they began. A new
    /// convergence cycle reads it again after five minutes or a clock rollback.
    private static let maximumPassSeconds: UInt64 = 300
    fileprivate var passStartedAt: UInt64?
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

    fileprivate func passIsCurrent(at instant: UInt64) -> Bool {
        guard let passStartedAt else { return true }
        return instant >= passStartedAt && instant - passStartedAt < Self.maximumPassSeconds
    }

    /// The first due script of this policy, with its start already recorded.
    func startNext(
        in policy: PolicyEnforcementContext, excluding attempted: Set<String>,
        provider: any HomebrewPolicyEnforcementContextProviding
    ) async throws -> ManagedScriptStart? {
        let records = try ledger.records()
        let startedAt = now()
        let scripts = try authority.scripts(in: policy)
        // The one that has waited longest goes first, so that a pass which ends
        // early cannot keep a later entry from ever starting. Ties keep the
        // signed order.
        let candidate = scripts.filter { script in
            !attempted.contains(script.identity) && script.schedule.isDue(
                revision: script.revision, lastStart: records[script.replayKey], now: startedAt
            )
        }.min { (records[$0.replayKey]?.startedAt ?? 0) < (records[$1.replayKey]?.startedAt ?? 0) }
        guard let candidate else { return nil }
        guard let admission = provider as? any ScriptAdmissionProviding else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let reservation = ManagedScriptRunRecord(
            revision: candidate.revision, startedAt: startedAt,
            once: candidate.onceReservation
        )
        let reserved = try await admission.withAcceptedHead { head in
            try checkAdmission(candidate, policy: policy, head: head)
            // Waiting for the lease or reading policy can span a sleep.
            guard passIsCurrent(at: now()) else { return false }
            guard candidate.admits(at: startedAt) else { throw HomebrewContainmentCoordinatorError.invalidState }
            try ledger.recordStart(of: candidate.replayKey, reservation, current: Set(scripts.map(\.replayKey)))
            return true
        }
        guard reserved else { return nil }
        // A withdrawal can win after reservation. Mint the start only inside
        // the final transaction; execution takes place after it returns.
        return try await admission.withAcceptedHead { head -> ManagedScriptStart? in
            try checkAdmission(candidate, policy: policy, head: head)
            guard try ledger.records()[candidate.replayKey] == reservation else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            // Verification and ledger I/O can outlast the authenticated session.
            // Recheck synchronously, still under the accepted-head transaction.
            try (authority as? ManagedScriptOnlineAuthority)?.checkBinding()
            try Task.checkCancellation()
            let instant = now()
            guard instant >= startedAt, candidate.admits(at: instant) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            // After reservation the durable start stays spent, as on interruption.
            guard passIsCurrent(at: instant) else { return nil }
            return ManagedScriptStart(script: candidate, startedAt: startedAt)
        }
    }

    private func checkAdmission(
        _ candidate: ManagedScript, policy: PolicyEnforcementContext, head: PolicyEnforcementContext
    ) throws {
        guard head.instanceId == policy.instanceId, head.deviceId == policy.deviceId,
              head.effectiveRevision == policy.effectiveRevision,
              head.authenticatedEnvelopeDigest == policy.authenticatedEnvelopeDigest,
              let current = try authority.scripts(in: head).first(where: { $0.identity == candidate.identity }),
              current == candidate, current.body.utf8.elementsEqual(candidate.body.utf8)
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        try Task.checkCancellation()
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

    /// Reserve and persist under the same lease. Never hold the lease across the POST.
    package func runAndDeliver(
        send: @Sendable (Data) async throws -> Void
    ) async throws {
        guard let ledger = plan.ledger as? DarwinManagedScriptRunLedger else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var attempted: Set<String> = []
        var pass = plan
        pass.passStartedAt = plan.now()
        while !Task.isCancelled {
            try await ledger.deliverPending(gate: invocationGate, send: send)
            guard pass.passIsCurrent(at: pass.now()) else { return }
            let lease = try invocationGate.acquire()
            defer { lease.release() }
            guard let run = try await coordinator.executeNextManagedScript(pass, excluding: attempted) else { return }
            let body = try ManagedScriptResultRecordV1.encode(run, limits: .pinned)
            try ledger.replacePendingResult(expected: nil, with: body)
            attempted.insert(run.identity)
        }
    }

    private func runNext(excluding attempted: Set<String>) async throws -> ManagedScriptRun? {
        let lease = try invocationGate.acquire()
        defer { lease.release() }
        return try await coordinator.executeNextManagedScript(plan, excluding: attempted)
    }
}

/// Project only the stable fields of the verified enrolment. Session and key
/// rotation must never produce a new namespace.
package struct ManagedScriptLedgerIdentity: Codable, Equatable, Sendable {
    private let origin: String
    private let instanceID: String
    private let deviceID: String

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            origin: fields.decode(String.self, forKey: .origin),
            instanceID: fields.decode(String.self, forKey: .instanceID),
            deviceID: fields.decode(String.self, forKey: .deviceID)
        )
    }

    fileprivate func matches(instance: String, device: String) -> Bool {
        instanceID == instance && deviceID == device
    }

    package init(origin: String, instanceID: String, deviceID: String) throws {
        guard EffectivePolicyProtocolV2.isCanonicalHTTPSOrigin(origin),
              UUID(uuidString: instanceID)?.uuidString.lowercased() == instanceID,
              UUID(uuidString: deviceID)?.uuidString.lowercased() == deviceID
        else { throw DarwinManagedScriptRunLedgerError.historyInvalid }
        self.origin = origin
        self.instanceID = instanceID
        self.deviceID = deviceID
    }
}

/// One existing private service home and one fixed leaf, shared by enrolment
/// and admission. The caller fences local operations with binding changes
/// and admission and rechecks the generation after each network round trip.
package final class DarwinManagedScriptRunLedger: ManagedScriptRunLedger, @unchecked Sendable {
    private typealias Failure = DarwinManagedScriptRunLedgerError
    private struct Envelope: Codable {
        let version: Int
        let identity: ManagedScriptLedgerIdentity
        let publicationID: String
        var records: [String: ManagedScriptRunRecord]
        var pending: Data?

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    // Serialise separately opened stores in this process. The caller's
    // containment lease excludes other processes across the whole operation.
    private static let lock = NSLock()
    private static let recordName = "managed-script-runs.v1.json"
    private static let temporaryName = ".managed-script-runs.v1.json.tmp"
    /// A local file cap, not a protocol bound.
    private static let maximumBytes = 1024 * 1024
    private let directory: String
    private let binding: ManagedScriptLedgerIdentity
    private let expectedPublicationID: String?

    // Faults can only stop an operation, never manufacture a successful sync.
    enum Interruption: Sendable {
        case earlyEOF, temporaryFileSync, publicationDirectorySync
    }
    private let interruption: Interruption?

    /// Fresh pending only. This instance cannot be used for admission.
    package convenience init(directory: String, binding: ManagedScriptLedgerIdentity) {
        self.init(directory: directory, binding: binding, expectedPublicationID: nil, interruption: nil)
    }

    /// Take the exact publication acknowledged by the server, never a value
    /// derived from local history. Eligible instances cannot initialise.
    package convenience init(directory: String, binding: ManagedScriptLedgerIdentity, expectedPublicationID: String) {
        self.init(directory: directory, binding: binding, expectedPublicationID: expectedPublicationID, interruption: nil)
    }

    init(directory: String, binding: ManagedScriptLedgerIdentity, expectedPublicationID: String?, interruption: Interruption?) {
        self.directory = directory
        self.binding = binding
        self.expectedPublicationID = expectedPublicationID
        self.interruption = interruption
    }

    /// Only the enrolment custodian may call this, immediately after an
    /// authenticated fresh pending decision for this exact binding. Never
    /// cache that decision. On uncertainty start again with a fresh inspect.
    package func prepareForFreshPending() throws -> String {
        guard expectedPublicationID == nil else { throw Failure.historyInvalid }
        return try withDirectory { parent in
            do {
                return try read(parent, sync: true, pending: true).publicationID
            } catch Failure.historyMissing {
                let empty = Envelope(version: 1, identity: binding, publicationID: UUID().uuidString.lowercased(), records: [:])
                try persist(empty.encoded(), in: parent, exclusive: true)
                // Return the durable winner, even if exclusive publication raced.
                return try read(parent, sync: true, pending: true).publicationID
            }
        }
    }

    /// Existing eligibility or a retry without creation authority.
    package func validateExisting() throws {
        try withDirectory { _ = try read($0, sync: true) }
    }

    package func records() throws -> [String: ManagedScriptRunRecord] {
        try withDirectory { try read($0).records }
    }

    package func recordStart(
        of identity: String, _ record: ManagedScriptRunRecord, current: Set<String>
    ) throws {
        try withDirectory { parent in
            var envelope = try read(parent)
            let previous = envelope.records[identity]
            guard envelope.pending == nil, !identity.isEmpty, current.contains(identity), record.revision > 0,
                  !identity.hasPrefix("admin:") || record.once != nil,
                  previous?.revision != record.revision || previous?.once != true,
                  record.revision >= (previous?.revision ?? 0), record.startedAt >= (previous?.startedAt ?? 0)
            else { throw Failure.persistenceFailure }
            envelope.records[identity] = record
            let bytes = try envelope.encoded()
            // Leave room for a base64 result before committing a consumed start.
            if record.once != nil, bytes.count + 2 * Int(ScriptResultIngress.maximumRecordBytes) > Self.maximumBytes {
                throw Failure.persistenceFailure
            }
            try persist(bytes, in: parent, exclusive: false)
        }
    }

    /// A single pending result back-pressures admission. Compare exact bytes before removing it.
    package func pendingResult() throws -> Data? {
        try withDirectory { try read($0).pending }
    }

    package func deliverPending(
        gate: any HomebrewContainmentInvocationGating, send: @Sendable (Data) async throws -> Void
    ) async throws {
        guard let body = try pendingResult() else { return }
        do {
            try await send(body)
        } catch is ScriptResultRejected {
            // The server refused these exact bytes for good, for example a result
            // that arrives after its signed entry expired. Resending them can
            // never succeed and would hold back every later start. The recorded
            // start stays.
        }
        let lease = try gate.acquire()
        defer { lease.release() }
        try replacePendingResult(expected: body, with: nil)
    }

    package func replacePendingResult(expected: Data?, with replacement: Data?) throws {
        try withDirectory { parent in
            var envelope = try read(parent)
            guard envelope.pending == expected, expected == nil || replacement == nil else {
                throw Failure.persistenceFailure
            }
            if let replacement {
                let result = try decodeManagedScriptResultV1(replacement)
                guard [ManagedScriptV1Constants.purposeAdmin, ManagedScriptV1Constants.purposeAttribute]
                          .contains(result.purpose),
                      binding.matches(instance: result.instanceId, device: result.deviceId),
                      let record = envelope.records[result.purpose + ":" + result.scriptId],
                      record.revision == result.scriptRevision, record.startedAt == result.startedAt
                else { throw Failure.persistenceFailure }
            }
            envelope.pending = replacement
            try persist(envelope.encoded(), in: parent, exclusive: false)
        }
    }

    private func withDirectory<Value>(_ body: (Int32) throws -> Value) throws -> Value {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard geteuid() != 0, directory.utf8.first == 0x2F, !directory.utf8.contains(0) else { throw Failure.historyInvalid }
        let parent = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else {
            if errno == ELOOP || errno == ENOTDIR { throw Failure.historyInvalid }
            throw Failure.storageUnavailable
        }
        defer { _ = close(parent) }
        var status = stat()
        guard fstat(parent, &status) == 0 else { throw Failure.storageUnavailable }
        guard status.st_uid == geteuid(), status.st_gid == getegid(), (status.st_mode & 0o7777) == S_IRWXU
        else { throw Failure.historyInvalid }
        return try body(parent)
    }

    private static func isPublicationID(_ value: String) -> Bool {
        value != "00000000-0000-0000-0000-000000000000" && UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    private func read(_ parent: Int32, sync: Bool = false, pending: Bool = false) throws -> Envelope {
        guard pending || expectedPublicationID.map(Self.isPublicationID) == true else { throw Failure.historyInvalid }
        var named = stat()
        guard fstatat(parent, Self.recordName, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { throw Failure.historyMissing }
            throw Failure.storageUnavailable
        }
        try checkFile(named)
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        let fileFD = openat(parent, Self.recordName, flags)
        guard fileFD >= 0 else { throw Failure.storageUnavailable }
        defer { _ = close(fileFD) }
        var status = stat()
        guard fstat(fileFD, &status) == 0, status.st_dev == named.st_dev, status.st_ino == named.st_ino,
              status.st_size == named.st_size
        else { throw Failure.storageUnavailable }
        try checkFile(status)
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = interruption == .earlyEOF ? 0 : Darwin.read(fileFD, &buffer, buffer.count)
            guard count >= 0 else { throw Failure.storageUnavailable }
            if count == 0 { break }
            guard bytes.count + count <= status.st_size else { throw Failure.storageUnavailable }
            bytes.append(buffer, count: count)
        }
        // A short or growing read is not proof of corrupt replay history.
        guard bytes.count == status.st_size else { throw Failure.storageUnavailable }
        // Accept only the closed local encoding, including no duplicate keys.
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes),
              envelope.version == 1, envelope.identity == binding,
              Self.isPublicationID(envelope.publicationID), pending || envelope.publicationID == expectedPublicationID,
              envelope.records.allSatisfy({
                  !$0.key.isEmpty && $0.value.revision > 0 && (!$0.key.hasPrefix("admin:") || $0.value.once != nil)
              }),
              (try? envelope.encoded()) == bytes else { throw Failure.historyInvalid }
        if sync {
            guard fsync(fileFD) == 0, fsync(parent) == 0,
                  fstatat(parent, Self.recordName, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  status.st_dev == named.st_dev, status.st_ino == named.st_ino, status.st_size == named.st_size
            else { throw Failure.storageUnavailable }
            try checkFile(named)
        }
        return envelope
    }

    private func checkFile(_ status: stat) throws {
        guard (status.st_mode & S_IFMT) == S_IFREG, status.st_nlink == 1,
              status.st_uid == geteuid(), status.st_gid == getegid(), (status.st_mode & 0o7777) == S_IRUSR | S_IWUSR,
              status.st_size > 0, status.st_size <= Self.maximumBytes
        else { throw Failure.historyInvalid }
    }

    private func persist(_ bytes: Data, in directoryFD: Int32, exclusive: Bool) throws {
        guard bytes.count <= Self.maximumBytes else { throw Failure.persistenceFailure }
        _ = unlinkat(directoryFD, Self.temporaryName, 0)
        let fileFD = openat(
            directoryFD, Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard fileFD >= 0 else { throw Failure.storageUnavailable }
        defer {
            _ = close(fileFD)
            _ = unlinkat(directoryFD, Self.temporaryName, 0)
        }
        guard fchmod(fileFD, S_IRUSR | S_IWUSR) == 0 else { throw Failure.storageUnavailable }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fileFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw Failure.storageUnavailable }
                offset += written
            }
        }
        var status = stat()
        guard interruption != .temporaryFileSync, fsync(fileFD) == 0, fstat(fileFD, &status) == 0
        else { throw Failure.storageUnavailable }
        try checkFile(status)
        // Swap requires an existing destination: reservation cannot recreate
        // a lost ledger. Only initial publication may install an absent leaf.
        let operation = exclusive ? RENAME_EXCL : RENAME_SWAP
        let flags = UInt32(operation | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        guard renameatx_np(directoryFD, Self.temporaryName, directoryFD, Self.recordName, flags) == 0 else {
            if exclusive && errno == EEXIST { return }
            throw Failure.storageUnavailable
        }
        guard interruption != .publicationDirectorySync, fsync(directoryFD) == 0 else { throw Failure.storageUnavailable }
    }
}

package enum DarwinManagedScriptRunLedgerError: Error, Equatable, Sendable {
    case historyMissing
    case historyInvalid
    case storageUnavailable
    case persistenceFailure
}
