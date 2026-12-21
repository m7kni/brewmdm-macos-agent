import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("managed script containment")
struct ManagedScriptContainmentTests {
    @Test("the accepted online administrator entry runs once and retries its exact evidence after restart")
    func onlineAdmissionAndRetry() async throws {
        let directory = try PrivateDirectory(seedLedger: true)
        let fixture = try await Fixture(scripts: [], ledgerDirectory: directory)
        let start = UInt64(Date().timeIntervalSince1970)
        let original = try await fixture.policyStore.publishOnline(issued: start, revision: 14)
        let unrelated = try ManagedScriptOnlineFixture.response(
            key: P256.Signing.PrivateKey(), issued: start, revision: 14, recurring: false
        )
        await #expect(throws: EffectivePolicyProtocolError.invalidSignature) {
            try await fixture.online(unrelated, now: { start }).runAndDeliver { _ in Issue.record("untrusted signer") }
        }
        #expect(try fixture.ledger.records().isEmpty)
        let identity = "10000000-0000-4000-8000-000000000001"
        let other = "attribute:" + identity
        try fixture.ledger.recordStart(of: other, .init(revision: 7, startedAt: start), current: [other])
        let sent = Evidence()
        let adapter = fixture.online(original, now: { start })
        await #expect(throws: ManagedScriptTestError.unavailable) {
            try await adapter.runAndDeliver { bytes in
                await sent.append(bytes)
                throw ManagedScriptTestError.unavailable
            }
        }
        let pending = try #require(try fixture.ledger.pendingResult())
        let record = try decodeManagedScriptResultV1(pending)
        #expect(record.purpose == "admin")
        #expect(record.scriptId == identity)
        #expect(record.effectiveRevision == 14)
        #expect(record.outcome.exitCode == 0)
        #expect(await fixture.runner.ran == [identity])
        let reopened = try await Fixture(scripts: [], ledgerDirectory: directory, policyStore: fixture.policyStore)
        let edited = try await fixture.policyStore.publishOnline(issued: start, revision: 15, recurring: true)
        try await reopened.online(edited, now: { start + 600 }).runAndDeliver { await sent.append($0) }
        #expect(await sent.values == [pending, pending])
        #expect(try reopened.ledger.pendingResult() == nil)
        #expect(await reopened.runner.ran.isEmpty)
        #expect(try reopened.ledger.records()[other]?.revision == 7)
        await #expect(throws: ManagedScriptPolicyError.invalidEntry) {
            try await adapter.runAndDeliver { _ in Issue.record("stale policy produced evidence") }
        }
    }

    @Test("an accepted online attribute assignment runs, reports through the result route and recurs from its start")
    func onlineAttributeAssignment() async throws {
        let fixture = try await Fixture(scripts: [])
        let start = UInt64(Date().timeIntervalSince1970)
        let original = try await fixture.policyStore.publishOnline(issued: start, revision: 14, attribute: true)
        let identity = "10000000-0000-4000-8000-000000000001"
        let sent = Evidence()
        try await fixture.online(original, now: { start }).runAndDeliver { await sent.append($0) }
        #expect(await fixture.runner.ran == [identity])
        let first = try #require(await sent.values.first)
        let record = try decodeManagedScriptResultV1(first)
        #expect(record.purpose == "attribute")
        #expect(record.scriptId == identity)
        #expect(record.scriptRevision == 7)
        #expect(record.effectiveRevision == 14)
        #expect(try fixture.ledger.pendingResult() == nil)
        #expect(try fixture.ledger.records()["attribute:" + identity] == ManagedScriptRunRecord(
            revision: 7, startedAt: start, once: false
        ))
        // The daemon checks every delivery against the attribute ingress bound.
        let directory = try PrivateDirectory(seedLedger: true)
        let admission = try ScriptPolicyAdmission(
            directory: directory.path, origin: "https://control.brewmdm.example",
            instanceID: "20000000-0000-4000-8000-000000000002", deviceID: "30000000-0000-4000-8000-000000000003",
            publicationID: directory.publicationID
        )
        let delivery = try admission.resultIdentity(first)
        #expect(delivery.runID == record.runId)
        #expect(delivery.maximumBytes == Int(ManagedScriptLimitsV1.attributeResultIngressBytes))
        // Recurrence follows the persisted start and the signed interval.
        try await fixture.online(original, now: { start + 899 }).runAndDeliver { await sent.append($0) }
        #expect(await sent.values.count == 1)
        try await fixture.online(original, now: { start + 900 }).runAndDeliver { await sent.append($0) }
        #expect(await fixture.runner.ran == [identity, identity])
        #expect(await sent.values.count == 2)
    }

    @Test("a pending result the server refuses for good is dropped, any other failure keeps it, and neither reopens the run")
    func rejectedResultIsDropped() async throws {
        let fixture = try await Fixture(scripts: [])
        let start = UInt64(Date().timeIntervalSince1970)
        let original = try await fixture.policyStore.publishOnline(issued: start, revision: 14, attribute: true)
        await #expect(throws: ManagedScriptTestError.unavailable) {
            try await fixture.online(original, now: { start }).runAndDeliver { _ in throw ManagedScriptTestError.unavailable }
        }
        let pending = try #require(try fixture.ledger.pendingResult())
        await #expect(throws: ManagedScriptTestError.unavailable) {
            try await fixture.ledger.deliverPending(gate: fixture.gate()) { _ in throw ManagedScriptTestError.unavailable }
        }
        #expect(try fixture.ledger.pendingResult() == pending)
        try await fixture.ledger.deliverPending(gate: fixture.gate()) { _ in throw ScriptResultRejected() }
        #expect(try fixture.ledger.pendingResult() == nil)
        #expect(try fixture.ledger.records()["attribute:10000000-0000-4000-8000-000000000001"]?.startedAt == start)
        try await fixture.online(original, now: { start }).runAndDeliver { _ in Issue.record("the refused run started again") }
        #expect(await fixture.runner.ran.count == 1)
    }

    @Test("exclusive expiry after durable reservation prevents final admission")
    func onlineExpiryAtAdmission() async throws {
        let fixture = try await Fixture(scripts: [])
        let start = UInt64(Date().timeIntervalSince1970)
        let original = try await fixture.policyStore.publishOnline(issued: start, revision: 14)
        let adapter = fixture.online(original, now: {
            (try? fixture.ledger.records().isEmpty) == true ? start : start + 3600
        })
        await #expect(throws: EffectivePolicyProtocolError.invalidTrust) {
            try await adapter.runAndDeliver { _ in Issue.record("expired policy produced evidence") }
        }
        #expect(try fixture.ledger.records()["admin:10000000-0000-4000-8000-000000000001"]?.once == true)
        #expect(await fixture.runner.ran.isEmpty)
        #expect(try fixture.ledger.pendingResult() == nil)
    }

    @Test("a script that never started is due")
    func firstRunIsDue() {
        #expect(ManagedScriptSchedule.once.isDue(revision: 1, lastStart: nil, now: 0))
        #expect(ManagedScriptSchedule.every(seconds: 60).isDue(revision: 1, lastStart: nil, now: 0))
    }

    @Test("a run-once script runs again only for a later revision")
    func onceIsPerRevision() {
        let last = ManagedScriptRunRecord(revision: 3, startedAt: 100)
        #expect(!ManagedScriptSchedule.once.isDue(revision: 3, lastStart: last, now: 1_000_000))
        #expect(!ManagedScriptSchedule.once.isDue(revision: 2, lastStart: last, now: 1_000_000))
        #expect(ManagedScriptSchedule.once.isDue(revision: 4, lastStart: last, now: 100))
    }

    @Test("a recurring script is due at its interval or a later revision, not on clock rollback")
    func everyFollowsInterval() {
        let last = ManagedScriptRunRecord(revision: 3, startedAt: 100)
        let schedule = ManagedScriptSchedule.every(seconds: 60)
        #expect(!schedule.isDue(revision: 3, lastStart: last, now: 159))
        #expect(schedule.isDue(revision: 3, lastStart: last, now: 160))
        #expect(schedule.isDue(revision: 4, lastStart: last, now: 101))
        #expect(!schedule.isDue(revision: 2, lastStart: last, now: 160))
        #expect(!schedule.isDue(revision: 3, lastStart: last, now: 99))
        #expect(!schedule.isDue(revision: 4, lastStart: last, now: 99))
    }

    @Test("due scripts of the current policy run once each, in order, with the start recorded first")
    func runsDueScripts() async throws {
        let fixture = try await Fixture(scripts: [
            script("a", revision: 2, schedule: .once),
            script("b", revision: 1, schedule: .every(seconds: 60)),
            script("c", revision: 5, schedule: .once),
        ])
        try fixture.ledger.recordStart(of: "c", ManagedScriptRunRecord(revision: 5, startedAt: 1), current: ["c"])

        let identities = try await fixture.runDueScripts().map(\.identity)

        #expect(identities == ["a", "b"])
        #expect(await fixture.runner.ran == ["a", "b"])
        #expect(await fixture.runner.recordedBeforeRun == [true, true])
        #expect(try fixture.ledger.records() == [
            "a": ManagedScriptRunRecord(revision: 2, startedAt: 1000),
            "b": ManagedScriptRunRecord(revision: 1, startedAt: 1000),
            "c": ManagedScriptRunRecord(revision: 5, startedAt: 1),
        ])
        #expect(try await fixture.runDueScripts().isEmpty)
    }

    @Test("a backwards clock cannot lower the durable recurring start")
    func rollbackDoesNotReserve() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 1, schedule: .every(seconds: 60))])
        let previous = ManagedScriptRunRecord(revision: 1, startedAt: 1001)
        try fixture.ledger.recordStart(of: "a", previous, current: ["a"])
        #expect(try await fixture.runDueScripts().isEmpty)
        #expect(try fixture.ledger.records() == ["a": previous])
        #expect(await fixture.runner.ran.isEmpty)
    }

    @Test("a missing initialised ledger is never treated as first use")
    func missingHistoryFailsClosed() async throws {
        let directory = try PrivateDirectory(seedLedger: true)
        let entry = script("a", revision: 1, schedule: .once)
        let fixture = try await Fixture(scripts: [entry], ledgerDirectory: directory)
        #expect(try await fixture.runDueScripts().count == 1)
        try FileManager.default.removeItem(atPath: directory.path + "/managed-script-runs.v1.json")
        let reopened = try await Fixture(scripts: [entry], ledgerDirectory: directory, policyStore: fixture.policyStore)
        await #expect(throws: DarwinManagedScriptRunLedgerError.historyMissing) { try await reopened.runDueScripts() }
        #expect(await reopened.runner.ran.isEmpty)
        #expect(throws: DarwinManagedScriptRunLedgerError.historyMissing) {
            try reopened.ledger.recordStart(of: "a", ManagedScriptRunRecord(revision: 1, startedAt: 1000), current: ["a"])
        }
    }

    @Test("an interval that is always due still runs once per cycle")
    func alwaysDueScriptRunsOncePerCycle() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 1, schedule: .every(seconds: 0))])
        #expect(try await fixture.runDueScripts().count == 1)
        #expect(await fixture.runner.ran == ["a"])
    }

    @Test("a script withdrawn while another runs does not start")
    func withdrawnScriptDoesNotStart() async throws {
        let fixture = try await Fixture(scripts: [
            script("a", revision: 1, schedule: .once), script("b", revision: 1, schedule: .once),
        ])
        let authority = fixture.authority
        await fixture.runner.whenRunning { authority.replace(with: []) }

        let identities = try await fixture.runDueScripts().map(\.identity)

        #expect(identities == ["a"])
        #expect(await fixture.runner.ran == ["a"])
    }

    @Test("nothing runs or is recorded without a verified policy")
    func unavailablePolicyRunsNothing() async throws {
        let fixture = try await Fixture(
            scripts: [script("a", revision: 1, schedule: .once)], policyAvailable: false
        )
        await #expect(throws: ManagedScriptTestError.unavailable) { try await fixture.runDueScripts() }
        #expect(await fixture.runner.ran.isEmpty)
        #expect(try fixture.ledger.records().isEmpty)
    }

    @Test("a start that cannot be recorded is not launched")
    func unrecordedStartIsNotLaunched() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 1, schedule: .once)])
        fixture.setLedgerDirectoryMode(0o500)
        await #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) {
            try await fixture.runDueScripts()
        }
        #expect(await fixture.runner.ran.isEmpty)
        fixture.setLedgerDirectoryMode(0o700)
        #expect(try await fixture.runDueScripts().count == 1)
    }

    @Test("a script does not run while the containment lease is held, and is still due afterwards")
    func containmentLeaseExcludesScripts() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 1, schedule: .once)])
        let lease = try fixture.gate().acquire()
        await #expect(throws: HomebrewContainmentCoordinatorError.operationInProgress) {
            try await fixture.runDueScripts()
        }
        #expect(await fixture.runner.ran.isEmpty)
        lease.release()
        #expect(try await fixture.runDueScripts().count == 1)
    }

    @Test("a running script excludes a second one and package operations", .timeLimit(.minutes(1)))
    func runningScriptHoldsTheCoordinator() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 1, schedule: .once)])
        let refusals = Refusals()
        let coordinator = fixture.coordinator
        let plan = fixture.plan
        let gate = fixture.gate()
        await fixture.runner.whenRunning {
            await refusals.record {
                _ = try await coordinator.executeNextManagedScript(plan, excluding: [])
            }
            await refusals.record {
                _ = try await coordinator.execute(
                    executionID: UUID(), operation: .uninstall,
                    target: HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/git")
                )
            }
            await refusals.record { try gate.acquire().release() }
        }

        #expect(try await fixture.runDueScripts().count == 1)
        #expect(await refusals.errors == [.operationInProgress, .operationInProgress, .operationInProgress])
    }

    @Test("the ledger survives a new instance and refuses a record it cannot trust")
    func ledgerIsDurableAndStrict() throws {
        let directory = try PrivateDirectory(seedLedger: true)
        let record = ManagedScriptRunRecord(revision: 7, startedAt: 12)
        try directory.ledger().recordStart(of: "a", record, current: ["a"])
        #expect(try directory.ledger().records() == ["a": record])

        let file = directory.path + "/managed-script-runs.v1.json"
        #expect(chmod(file, 0o644) == 0)
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try directory.ledger().records() }
        #expect(chmod(file, 0o600) == 0)
        try Data("not json".utf8).write(to: URL(filePath: file))
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try directory.ledger().records() }
    }

    @Test("the ledger accepts only a canonical enrolment origin and UUID pair")
    func canonicalLedgerIdentity() throws {
        let directory = try PrivateDirectory()
        for origin in [
            "http://control.example", "https://control.example/", "https://control.example?other",
            "https://CONTROL.example", "https://control.example:443", "https://control.example:08443",
        ] {
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try directory.ledger(origin: origin) }
        }
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try directory.ledger(instanceID: "unknown") }
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try directory.ledger(deviceID: "") }
        let publication = try directory.ledger(origin: "https://control.example:8443", pending: true).prepareForFreshPending()
        try directory.ledger(origin: "https://control.example:8443", publication: publication).validateExisting()
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) {
            try directory.ledger(origin: "https://control.example", publication: publication).validateExisting()
        }
    }

    @Test("only fresh pending creates; a lost acknowledgement cannot erase reservations")
    func ledgerReadiness() throws {
        let directory = try PrivateDirectory()
        defer { withExtendedLifetime(directory) {} }
        let file = URL(filePath: directory.path + "/managed-script-runs.v1.json")
        #expect(throws: DarwinManagedScriptRunLedgerError.historyMissing) { try directory.ledger().validateExisting() }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let pending = try directory.ledger(pending: true)
        let publication = try pending.prepareForFreshPending()
        #expect(UUID(uuidString: publication)?.uuidString.lowercased() == publication)
        let eligible = try directory.ledger(publication: publication)
        try eligible.validateExisting()
        #expect(try eligible.records().isEmpty)
        let start = ManagedScriptRunRecord(revision: 2, startedAt: 5)
        try eligible.recordStart(of: "first", start, current: ["first"])
        let prior = try Data(contentsOf: file)
        #expect(try pending.prepareForFreshPending() == publication)
        try directory.ledger(publication: publication).validateExisting()
        #expect(try Data(contentsOf: file) == prior)
        #expect(try eligible.records() == ["first": start])
        for pendingForeign in try [
            directory.ledger(origin: "https://foreign.example", pending: true),
            directory.ledger(instanceID: "20000000-0000-4000-8000-000000000009", pending: true),
            directory.ledger(deviceID: "30000000-0000-4000-8000-000000000009", pending: true),
        ] {
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try pendingForeign.prepareForFreshPending() }
            #expect(try Data(contentsOf: file) == prior)
        }
        for foreign in try [
            directory.ledger(origin: "https://foreign.example", publication: publication),
            directory.ledger(instanceID: "20000000-0000-4000-8000-000000000009", publication: publication),
            directory.ledger(deviceID: "30000000-0000-4000-8000-000000000009", publication: publication),
        ] {
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try foreign.validateExisting() }
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try foreign.records() }
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) {
                try foreign.recordStart(of: "next", start, current: ["next"])
            }
            #expect(try Data(contentsOf: file) == prior)
        }
    }

    @Test("the acknowledged publication cannot be replaced under the same enrolment")
    func ledgerPublicationMismatch() throws {
        let directory = try PrivateDirectory()
        defer { withExtendedLifetime(directory) {} }
        let file = URL(filePath: directory.path + "/managed-script-runs.v1.json")
        let pending = try directory.ledger(pending: true)
        let first = try pending.prepareForFreshPending()
        let eligible = try directory.ledger(publication: first)
        let start = ManagedScriptRunRecord(revision: 1, startedAt: 22)
        try eligible.recordStart(of: "original", start, current: ["original"])
        try FileManager.default.removeItem(at: file)
        #expect(throws: DarwinManagedScriptRunLedgerError.historyMissing) { try eligible.validateExisting() }
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try eligible.prepareForFreshPending() }
        #expect(!FileManager.default.fileExists(atPath: file.path))

        // Model a second pending publication before the first acknowledgement
        // becomes visible. It must never satisfy the first acknowledgement.
        let second = try pending.prepareForFreshPending()
        #expect(first != second)
        let replacement = try Data(contentsOf: file)
        for rejected in try [eligible, pending, directory.ledger(publication: "")] {
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try rejected.validateExisting() }
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try rejected.records() }
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) {
                try rejected.recordStart(of: "next", start, current: ["next"])
            }
        }
        #expect(try Data(contentsOf: file) == replacement)
        try directory.ledger(publication: second).validateExisting()
        #expect(try pending.prepareForFreshPending() == second)
        #expect(try Data(contentsOf: file) == replacement)
    }

    @Test("a short read cannot latch invalid history or permit a replacement")
    func interruptedLedgerRead() throws {
        let directory = try PrivateDirectory(seedLedger: true)
        let file = URL(filePath: directory.path + "/managed-script-runs.v1.json")
        let start = ManagedScriptRunRecord(revision: 7, startedAt: 12)
        try directory.ledger().recordStart(of: "first", start, current: ["first"])
        let prior = try Data(contentsOf: file)
        let partial = try directory.ledger(interruption: .earlyEOF)
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) { try partial.validateExisting() }
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) {
            try directory.ledger(pending: true, interruption: .earlyEOF).prepareForFreshPending()
        }
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) {
            try partial.recordStart(of: "next", start, current: ["next"])
        }
        #expect(try Data(contentsOf: file) == prior)
        try directory.ledger().validateExisting()
        #expect(try directory.ledger().records() == ["first": start])
        try Data(prior.dropLast()).write(to: file)
        try #require(chmod(file.path, 0o600) == 0)
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try directory.ledger().validateExisting() }
    }

    @Test("a sync failure cannot report readiness or a successful reservation")
    func interruptedLedgerPublication() throws {
        let directory = try PrivateDirectory()
        let file = URL(filePath: directory.path + "/managed-script-runs.v1.json")
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) {
            try directory.ledger(pending: true, interruption: .temporaryFileSync).prepareForFreshPending()
        }
        #expect(throws: DarwinManagedScriptRunLedgerError.historyMissing) { try directory.ledger().validateExisting() }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) {
            try directory.ledger(pending: true, interruption: .publicationDirectorySync).prepareForFreshPending()
        }
        let installed = try Data(contentsOf: file)
        let publication = try directory.ledger(pending: true).prepareForFreshPending()
        #expect(try Data(contentsOf: file) == installed)
        let eligible = try directory.ledger(publication: publication)
        try eligible.validateExisting()
        #expect(try eligible.records().isEmpty)

        let before = try directory.ledger(publication: publication, interruption: .temporaryFileSync)
        let after = try directory.ledger(publication: publication, interruption: .publicationDirectorySync)
        let start = ManagedScriptRunRecord(revision: 3, startedAt: 42)
        try eligible.recordStart(of: "first", start, current: ["first"])
        let prior = try Data(contentsOf: file)
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) {
            try before.recordStart(of: "next", start, current: ["next"])
        }
        #expect(try Data(contentsOf: file) == prior)
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) {
            try after.recordStart(of: "next", start, current: ["next"])
        }
        try directory.ledger(publication: publication).validateExisting()
        #expect(try eligible.records() == ["first": start, "next": start])
    }

    @Test("unavailable storage is retryable, not evidence of a missing history")
    func unavailableStorage() throws {
        let directory = try PrivateDirectory()
        defer { withExtendedLifetime(directory) {} }
        let temporary = directory.path + "/.managed-script-runs.v1.json.tmp"
        try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: false)
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) { try directory.ledger(pending: true).prepareForFreshPending() }
        #expect(throws: DarwinManagedScriptRunLedgerError.historyMissing) { try directory.ledger().validateExisting() }
        try FileManager.default.removeItem(atPath: temporary)
        let publication = try directory.ledger(pending: true).prepareForFreshPending()
        let eligible = try directory.ledger(publication: publication)
        try eligible.validateExisting()
        let start = ManagedScriptRunRecord(revision: 5, startedAt: 7)
        try eligible.recordStart(of: "first", start, current: ["first"])
        try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: false)
        #expect(throws: DarwinManagedScriptRunLedgerError.storageUnavailable) {
            try eligible.recordStart(of: "second", start, current: ["second"])
        }
        #expect(try eligible.records() == ["first": start])
    }

    @Test("neither legacy maps, unknown formats nor unsafe links can be adopted or reset")
    func rejectUnknownHistory() throws {
        let directory = try PrivateDirectory(seedLedger: true)
        defer { withExtendedLifetime(directory) {} }
        let file = URL(filePath: directory.path + "/managed-script-runs.v1.json")
        let original = try String(contentsOf: file, encoding: .utf8)
        let pending = try directory.ledger(pending: true)
        let field = "\"publicationID\":\"\(directory.publicationID)\","
        try #require(original.contains(field))
        for raw in ["{}", #"{"a":{"revision":1,"startedAt":2}}"#,
                    original.replacingOccurrences(of: field, with: ""),
                    original.replacingOccurrences(of: directory.publicationID, with: "invalid"),
                    original.replacingOccurrences(of: directory.publicationID, with: "00000000-0000-0000-0000-000000000000"),
                    original.replacingOccurrences(of: directory.publicationID, with: "AAAAAAAA-0000-4000-8000-000000000001"),
                    original.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
                    original.replacingOccurrences(of: #""records":{}"#, with: #""records":{},"records":{}"#)] {
            let bytes = Data(raw.utf8)
            try bytes.write(to: file)
            try #require(chmod(file.path, 0o600) == 0)
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try pending.prepareForFreshPending() }
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try directory.ledger().validateExisting() }
            #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try directory.ledger().records() }
            #expect(try Data(contentsOf: file) == bytes)
        }
        try Data(original.utf8).write(to: file)
        try #require(chmod(file.path, 0o600) == 0)
        let copy = directory.path + "/copy"
        try #require(link(file.path, copy) == 0)
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try pending.prepareForFreshPending() }
        try FileManager.default.removeItem(at: file)
        try #require(symlink(copy, file.path) == 0)
        #expect(throws: DarwinManagedScriptRunLedgerError.historyInvalid) { try pending.prepareForFreshPending() }
        #expect(try String(contentsOf: file, encoding: .utf8) == original)
    }

    @Test("a withdrawn script that returns does not run again")
    func returningScriptStaysDone() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 1, schedule: .once)])
        #expect(try await fixture.runDueScripts().count == 1)
        fixture.authority.replace(with: [script("b", revision: 1, schedule: .once)])
        #expect(try await fixture.runDueScripts().map(\.identity) == ["b"])
        fixture.authority.replace(with: [script("a", revision: 1, schedule: .once)])
        #expect(try await fixture.runDueScripts().isEmpty)
    }

    @Test("withdrawal churn and restart cannot make a recorded once revision due")
    func ledgerRetainsWithdrawnScripts() async throws {
        let directory = try PrivateDirectory(seedLedger: true)
        let ledger = try directory.ledger()
        let earlier = (0...256).map { "withdrawn-\($0)" }
        for (offset, identity) in earlier.enumerated() {
            try ledger.recordStart(
                of: identity, ManagedScriptRunRecord(revision: 1, startedAt: UInt64(offset + 10)),
                current: Set(earlier + ["oldest"])
            )
        }
        try ledger.recordStart(
            of: "oldest", ManagedScriptRunRecord(revision: 1, startedAt: 1), current: Set(earlier + ["oldest"])
        )
        #expect(try ledger.records().count == earlier.count + 1)

        try ledger.recordStart(
            of: "new", ManagedScriptRunRecord(revision: 1, startedAt: 5), current: ["new", "oldest"]
        )

        let restarted = try await Fixture(
            scripts: [script("withdrawn-0", revision: 1, schedule: .once)], ledgerDirectory: directory
        )
        #expect(try Set(restarted.ledger.records().keys) == Set(earlier + ["new", "oldest"]))
        #expect(try await restarted.runDueScripts().isEmpty)
        #expect(await restarted.runner.ran.isEmpty)
    }

    @Test("a full ledger refuses another start without losing a withdrawn revision")
    func fullLedgerPreservesHistory() throws {
        let directory = try PrivateDirectory()
        defer { withExtendedLifetime(directory) {} }
        let ledger = try directory.ledger()
        let start = ManagedScriptRunRecord(revision: 3, startedAt: 1)
        let next = "20000000-0000-4000-8000-000000000001"
        let entryBytes = try JSONEncoder().encode([next: start]).count - 1
        let prefix = #"{"identity":{"deviceID":"30000000-0000-4000-8000-000000000003","#
            + #""instanceID":"20000000-0000-4000-8000-000000000002","origin":"https://control.brewmdm.example"},"#
            + #""publicationID":"40000000-0000-4000-8000-000000000004","records":"#
        let suffix = #","version":1}"#
        let capacity = (1_048_576 - prefix.utf8.count - suffix.utf8.count - 1) / entryBytes
        let old = Dictionary(uniqueKeysWithValues: (0..<capacity).map { index in
            (String(format: "10000000-0000-4000-8000-%012d", index), start)
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try Data(prefix.utf8) + encoder.encode(old) + Data(suffix.utf8)
        try #require(data.count <= 1_048_576)
        let path = directory.path + "/managed-script-runs.v1.json"
        try data.write(to: URL(filePath: path))
        try #require(chmod(path, 0o600) == 0)
        try #require(try ledger.records() == old)
        #expect(throws: DarwinManagedScriptRunLedgerError.persistenceFailure) {
            try ledger.recordStart(of: next, start, current: [next])
        }
        let persisted = try Data(contentsOf: URL(filePath: path))
        #expect(persisted == data)
    }

    @Test("a different authenticated head after reservation refuses launch even at the same revision")
    func changedHeadRefusesLaunch() async throws {
        let fixture = try await Fixture(
            scripts: [script("a", revision: 1, schedule: .once)], publication: .differentDigest
        )
        await #expect(throws: HomebrewContainmentCoordinatorError.invalidState) {
            try await fixture.runDueScripts()
        }
        #expect(await fixture.runner.ran.isEmpty)
        #expect(try fixture.ledger.records()["a"] == ManagedScriptRunRecord(revision: 1, startedAt: 1000))
        #expect(try await fixture.runDueScripts().isEmpty)
    }

    @Test("signed withdrawal wins before reservation or before final admission", arguments: [true, false])
    func withdrawalSerialisesWithAdmission(beforeReservation: Bool) async throws {
        let directory = try PrivateDirectory(seedLedger: true)
        let entry = script("a", revision: 1, schedule: .once)
        let fixture = try await Fixture(
            scripts: [entry], ledgerDirectory: directory,
            publication: beforeReservation ? .beforeReservation : .afterReservation
        )
        await #expect(throws: HomebrewContainmentCoordinatorError.invalidState) { try await fixture.runDueScripts() }
        #expect(try fixture.ledger.records().isEmpty == beforeReservation)
        #expect(await fixture.runner.ran.isEmpty)
        try await fixture.policyStore.publish(revision: 15)
        let reopened = try await Fixture(scripts: [entry], ledgerDirectory: directory, policyStore: fixture.policyStore)
        let runs = try await reopened.runDueScripts()
        #expect(runs.map(\.identity) == (beforeReservation ? ["a"] : []))
    }

    @Test("a snapshot-only provider cannot reserve a start")
    func snapshotCannotAdmit() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 1, schedule: .once)], snapshotOnly: true)
        await #expect(throws: HomebrewContainmentCoordinatorError.invalidState) { try await fixture.runDueScripts() }
        #expect(try fixture.ledger.records().isEmpty)
        #expect(await fixture.runner.ran.isEmpty)
    }

    @Test("reservation and final admission use store transactions, but the runner does not")
    func admissionIsInsidePublicationLock() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 1, schedule: .once)])
        await fixture.runner.whenRunning { #expect(!FixturePolicyStore.inTransaction) }
        #expect(try await fixture.runDueScripts().count == 1)
        #expect(fixture.authority.transactionReads == 2)
    }

    @Test("the default launch boundary refuses value collection before creating a workspace")
    func noNetworkDeniedContext() async throws {
        let workspace = try PrivateDirectory()
        // Even the unfixed runner cannot stage a body: the parent does not exist.
        let root = workspace.path + "/missing/runs"
        let account = ManagedScriptServiceAccount(userID: getuid(), groupID: getgid())
        try #require(account.userID != 0 && account.groupID != 0)
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: root,
            limits: try #require(ManagedScriptLimits(bodyBytes: 128, outputBytes: 128, timeoutSeconds: 5)),
            serviceAccount: { account }
        )
        let fixture = try await Fixture(
            scripts: [script("a", revision: 1, schedule: .once, body: "fixture-marker")], executionRunner: runner
        )
        let result = try #require(try await fixture.runDueScripts().first?.result)
        #expect(result.outcome == .refused(.contextUnavailable))
        #expect(result.standardOutput == .empty)
        #expect(result.standardError == .empty)
        #expect(!FileManager.default.fileExists(atPath: root))
        withExtendedLifetime(workspace) {}
    }

    @Test("an administrator script with an unauthorised context is refused, never run in another", arguments: [
        ManagedScriptExecutionContext.coordinatorRoot, .signedInUser, .daemonNonRoot,
    ])
    func unavailableContextIsRefused(context: ManagedScriptExecutionContext) async throws {
        let fixture = try await Fixture(scripts: [adminScript("a", context: context)])

        let runs = try await fixture.runDueScripts()

        #expect(runs.map(\.result.outcome) == [.refused(.contextUnavailable)])
        #expect(await fixture.runner.ran.isEmpty)
        #expect(try fixture.ledger.records() == ["a": ManagedScriptRunRecord(revision: 1, startedAt: 1000)])
        #expect(try await fixture.runDueScripts().isEmpty)
    }

    @Test("containment runs as the expected non-root identity or refuses to launch", arguments: [true, false])
    func usesOnlyTheServiceAccount(accountAvailable: Bool) async throws {
        let workspace = try PrivateDirectory()
        let workspaceRoot = workspace.path + "/runs"
        let account = ManagedScriptServiceAccount(userID: getuid(), groupID: getgid())
        try #require(account.userID != 0 && account.groupID != 0)
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: workspaceRoot,
            limits: try #require(ManagedScriptLimits(bodyBytes: 128, outputBytes: 128, timeoutSeconds: 5)),
            serviceAccount: { accountAvailable ? account : nil },
            executablePaths: { _, interpreter in interpreter.executablePaths }
        )
        let fixture = try await Fixture(
            scripts: [script("a", revision: 1, schedule: .once, body: "/usr/bin/id -u && /usr/bin/id -g")],
            executionRunner: runner
        )

        let result = try #require(try await fixture.runDueScripts().first?.result)

        if accountAvailable {
            #expect(result.outcome == .exited(status: 0))
            #expect(result.standardOutput.text == "\(account.userID)\n\(account.groupID)\n")
        } else {
            #expect(result.outcome == .refused(.contextUnavailable))
            #expect(result.standardOutput == .empty)
            #expect(!FileManager.default.fileExists(atPath: workspace.path + "/runs"))
        }
        withExtendedLifetime(workspace) {}
    }

    @Test("a refused administrator script does not hold back the service-account script after it")
    func refusalDoesNotBlockLaterScripts() async throws {
        let fixture = try await Fixture(scripts: [
            adminScript("a", context: .coordinatorRoot), script("b", revision: 1, schedule: .once),
        ])

        let runs = try await fixture.runDueScripts()

        #expect(runs.map(\.identity) == ["a", "b"])
        #expect(runs.map(\.result.outcome) == [.refused(.contextUnavailable), .exited(status: 0)])
        #expect(await fixture.runner.ran == ["b"])
    }

    @Test("each run is bound to the verified enrolment and to the policy revision it started under")
    func runIsBoundToPolicy() async throws {
        let fixture = try await Fixture(scripts: [script("a", revision: 2, schedule: .once)])

        let run = try #require(try await fixture.runDueScripts().first)

        #expect(run.binding.instanceId == "20000000-0000-4000-8000-000000000002")
        #expect(run.binding.deviceId == "30000000-0000-4000-8000-000000000003")
        #expect(run.binding.effectiveRevision == 13)
        #expect(run.binding.startedAt == 1000)
        #expect(UUID(uuidString: run.binding.runId)?.uuidString.lowercased() == run.binding.runId)
        #expect(run.result.revision == 2)
    }

    @Test("a script's description does not carry its body")
    func descriptionHidesBody() {
        let value = ManagedScript(
            identity: "a", revision: 1, purpose: .admin, interpreter: .zsh, executionContext: .coordinatorRoot,
            schedule: .once, runLimits: ManagedScriptRunLimits(timeoutMilliseconds: 1000, outputBytesPerStream: 128),
            body: "body-marker"
        )
        #expect(!String(describing: value).contains("body-marker"))
        #expect(!String(reflecting: value).contains("body-marker"))
        var dumped = ""
        dump(value, to: &dumped)
        #expect(!dumped.contains("body-marker"))
    }
}

extension ManagedScriptContainmentTests {
    @Test("an open pipe at leader exit cannot supply an observation", .timeLimit(.minutes(1)), arguments: [true, false])
    func requiresBothPipeEnds(holdOutput: Bool) async throws {
        let workspace = try PrivateDirectory()
        defer { withExtendedLifetime(workspace) {} }
        let account = ManagedScriptServiceAccount(userID: getuid(), groupID: getgid())
        try #require(account.userID != 0 && account.groupID != 0)
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: workspace.path + "/runs",
            limits: try #require(ManagedScriptLimits(bodyBytes: 128, outputBytes: 128, timeoutSeconds: 5)),
            serviceAccount: { account }, executablePaths: { _, interpreter in interpreter.executablePaths }
        )
        // Leave just one pipe open. Stdout ends on a line boundary and stderr has no bytes.
        let redirect = holdOutput ? "2>/dev/null" : ">/dev/null"
        let entry = script(
            "10000000-0000-4000-8000-000000000002", revision: 1, schedule: .every(seconds: 3600),
            body: "echo fixture\nexec \(redirect)\n/bin/sleep 300 &"
        )
        let fixture = try await Fixture(scripts: [entry], executionRunner: runner)
        let run = try #require(try await fixture.runDueScripts().first)
        let bytes = try ManagedScriptResultRecordV1.encode(run, limits: managedScriptManifestLimits())
        let record = try decodeManagedScriptResultV1(bytes)
        #expect(record.outcome.exitCode == 0)
        #expect(record.stdout?.maskedText == "fixture\n")
        #expect(record.stdout?.truncated == holdOutput)
        #expect(record.stderr?.truncated == !holdOutput)
        #expect(record.attribute == nil)
    }

    @Test("a changed revision runs under the lease and only a complete child result carries a value")
    func reportsChangedAttributeRevision() async throws {
        let workspace = try PrivateDirectory()
        defer { withExtendedLifetime(workspace) {} }
        let account = ManagedScriptServiceAccount(userID: getuid(), groupID: getgid())
        try #require(account.userID != 0 && account.groupID != 0)
        // Use the test account and a real interpreter, without claiming a production reader.
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: workspace.path + "/runs",
            limits: try #require(ManagedScriptLimits(bodyBytes: 128, outputBytes: 128, timeoutSeconds: 5)),
            serviceAccount: { account }, executablePaths: { _, interpreter in interpreter.executablePaths }
        )
        let fixture = try await Fixture(scripts: [], executionRunner: runner)
        let limits = try managedScriptManifestLimits()
        let cases = ["/usr/bin/id -u", "printf '%0200d' 1", "/bin/sleep 10", "exit 7"]
        for (index, body) in cases.enumerated() {
            let revision = UInt64(index + 1)
            fixture.authority.replace(with: [script(
                "10000000-0000-4000-8000-000000000002", revision: revision, schedule: .every(seconds: 3600), body: body
            )])
            let run = try #require(try await fixture.runDueScripts().first)
            let bytes = try ManagedScriptResultRecordV1.encode(run, limits: limits)
            let record = try decodeManagedScriptResultV1(bytes)
            #expect(record.scriptRevision == revision)
            #expect(try await fixture.runDueScripts().isEmpty)
            if index == 0 {
                #expect(record.attribute?.value == .string(String(account.userID)))
            } else {
                #expect(record.attribute == nil)
                if index == 1 { #expect(record.stdout?.truncated == true) }
                if index == 2 { #expect(record.outcome.kind == "timed-out") }
                if index == 3 { #expect(record.outcome.exitCode == 7) }
            }
        }
    }
}

extension ManagedScriptContainmentTests {
    @Test("a collected value that reads as a command stays data, and nothing runs it", .timeLimit(.minutes(1)))
    func collectedValueStaysData() async throws {
        let workspace = try PrivateDirectory()
        defer { withExtendedLifetime(workspace) {} }
        let account = ManagedScriptServiceAccount(userID: getuid(), groupID: getgid())
        try #require(account.userID != 0 && account.groupID != 0)
        // The production interpreter choice, with the test account in place of the service account.
        let runner = MacOSManagedScriptRunner(
            workspaceRoot: workspace.path + "/runs",
            limits: try #require(ManagedScriptLimits(bodyBytes: 256, outputBytes: 128, timeoutSeconds: 5)),
            serviceAccount: { account }
        )
        let marker = workspace.path + "/m"
        let value = "$(/usr/bin/touch \(marker))"
        let fixture = try await Fixture(scripts: [script(
            "10000000-0000-4000-8000-000000000002", revision: 1, schedule: .every(seconds: 3600),
            body: "printf '%s\\n' '\(value)'"
        )], executionRunner: runner)
        let run = try #require(try await fixture.runDueScripts().first)
        let record = try decodeManagedScriptResultV1(
            ManagedScriptResultRecordV1.encode(run, limits: managedScriptManifestLimits())
        )
        #expect(record.attribute?.value == .string(value))
        #expect(!FileManager.default.fileExists(atPath: marker))
    }
}

private struct Fixture: Sendable {
    let authority: ScriptAuthority
    let runner: RecordingScriptRunner
    let ledger: DarwinManagedScriptRunLedger
    let coordinator: HomebrewContainmentCoordinator
    let plan: ManagedScriptRunPlan
    let policyStore: FixturePolicyStore
    private let gateDirectory: PrivateDirectory
    private let ledgerDirectory: PrivateDirectory

    init(
        scripts: [ManagedScript], policyAvailable: Bool = true, executionRunner: (any ManagedScriptRunning)? = nil,
        ledgerDirectory directory: PrivateDirectory? = nil, publication: Publication? = nil,
        policyStore existingStore: FixturePolicyStore? = nil, snapshotOnly: Bool = false
    ) async throws {
        if let existingStore {
            policyStore = existingStore
        } else {
            policyStore = try await FixturePolicyStore(publication: publication)
        }
        authority = ScriptAuthority(scripts)
        gateDirectory = try PrivateDirectory()
        ledgerDirectory = try directory ?? PrivateDirectory(seedLedger: true)
        let ledger = try ledgerDirectory.ledger()
        self.ledger = ledger
        runner = RecordingScriptRunner(ledger: ledger)
        let provider: any HomebrewPolicyEnforcementContextProviding
        let accepted = ManagedScriptPolicyProvider(store: policyStore, authority: policyStore.authority)
        if !policyAvailable {
            provider = HomebrewPolicyEnforcementContextProvider { throw ManagedScriptTestError.unavailable }
        } else if snapshotOnly {
            provider = HomebrewPolicyEnforcementContextProvider { try await accepted.enforcementContext() }
        } else {
            provider = accepted
        }
        coordinator = HomebrewContainmentCoordinator(
            policyProvider: provider,
            predictor: UnusedContainmentPorts(),
            stateCollector: UnusedContainmentPorts(),
            executor: UnusedContainmentPorts(),
            reportSink: HomebrewContainmentReportSink { _ in throw ManagedScriptTestError.unavailable },
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )
        plan = ManagedScriptRunPlan(authority: authority, ledger: ledger, runner: executionRunner ?? runner, now: { 1000 })
    }

    func online(_ bytes: Data, now: @escaping @Sendable () -> UInt64) -> ManagedScriptContainmentAdapter {
        let source = ManagedScriptOnlineAuthority(
            original: bytes, instanceID: "20000000-0000-4000-8000-000000000002",
            deviceID: "30000000-0000-4000-8000-000000000003", now: now, checkBinding: {}
        )
        return ManagedScriptContainmentAdapter(
            invocationGate: gate(), coordinator: coordinator,
            plan: ManagedScriptRunPlan(authority: source, ledger: ledger, runner: runner, now: now)
        )
    }

    func gate() -> DarwinHomebrewContainmentInvocationGate {
        DarwinHomebrewContainmentInvocationGate(
            testDirectory: gateDirectory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
    }

    func setLedgerDirectoryMode(_ mode: mode_t) {
        #expect(chmod(ledgerDirectory.path, mode) == 0)
    }

    @discardableResult
    func runDueScripts() async throws -> [ManagedScriptRun] {
        let results = Results()
        try await ManagedScriptContainmentAdapter(
            invocationGate: gate(), coordinator: coordinator, plan: plan
        ).runDueScripts { await results.append($0) }
        return await results.values
    }
}

private actor Evidence {
    private(set) var values: [Data] = []
    func append(_ body: Data) { values.append(body) }
}

private actor Results {
    private(set) var values: [ManagedScriptRun] = []

    func append(_ run: ManagedScriptRun) { values.append(run) }
}

private actor Refusals {
    private(set) var errors: [HomebrewContainmentCoordinatorError] = []

    func record(_ body: @Sendable () async throws -> Void) async {
        do {
            try await body()
        } catch let error as HomebrewContainmentCoordinatorError {
            errors.append(error)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}

private actor RecordingScriptRunner: ManagedScriptRunning {
    private let ledger: any ManagedScriptRunLedger
    private var hook: @Sendable () async -> Void = {}
    private(set) var ran: [String] = []
    private(set) var recordedBeforeRun: [Bool] = []

    init(ledger: any ManagedScriptRunLedger) {
        self.ledger = ledger
    }

    func whenRunning(_ hook: @escaping @Sendable () async -> Void) { self.hook = hook }

    func run(_ script: ManagedScript) async -> ManagedScriptResult {
        ran.append(script.identity)
        recordedBeforeRun.append((try? ledger.records())?[script.identity]?.revision == script.revision)
        await hook()
        return ManagedScriptResult(script: script, outcome: .exited(status: 0))
    }
}

private final class ScriptAuthority: ManagedScriptAuthorityReading, @unchecked Sendable {
    private let lock = NSLock()
    private var current: [ManagedScript]
    private var lockedReads = 0
    var transactionReads: Int { lock.withLock { lockedReads } }

    init(_ scripts: [ManagedScript]) {
        current = scripts
    }

    func replace(with scripts: [ManagedScript]) {
        lock.withLock { current = scripts }
    }

    func scripts(in policy: PolicyEnforcementContext) -> [ManagedScript] {
        lock.withLock {
            if FixturePolicyStore.inTransaction { lockedReads += 1 }
            return policy.effectiveRevision == 14 ? [] : current
        }
    }
}

private struct UnusedContainmentPorts: HomebrewDependencyPlanPredicting, HomebrewAuthoritativeStateCollecting,
    HomebrewFixedOperationExecuting
{
    func predict(
        operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1
    ) throws -> HomebrewDependencyPlanV2 { throw ManagedScriptTestError.unavailable }

    func collect() throws -> HomebrewAuthoritativePackageState { throw ManagedScriptTestError.unavailable }

    func execute(operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1) throws {
        throw ManagedScriptTestError.unavailable
    }

    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?
    ) throws {
        throw ManagedScriptTestError.unavailable
    }
}

private final class PrivateDirectory: Sendable {
    let path: String
    let publicationID: String

    init(seedLedger: Bool = false) throws {
        path = "/private/tmp/brewmdm-managed-script-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        guard chown(path, geteuid(), getegid()) == 0, chmod(path, S_IRWXU) == 0 else {
            throw ManagedScriptTestError.unavailable
        }
        if seedLedger {
            let binding = try ManagedScriptLedgerIdentity(
                origin: "https://control.brewmdm.example", instanceID: "20000000-0000-4000-8000-000000000002",
                deviceID: "30000000-0000-4000-8000-000000000003"
            )
            publicationID = try DarwinManagedScriptRunLedger(directory: path, binding: binding).prepareForFreshPending()
        } else {
            publicationID = "40000000-0000-4000-8000-000000000004"
        }
    }

    func ledger(
        origin: String = "https://control.brewmdm.example",
        instanceID: String = "20000000-0000-4000-8000-000000000002",
        deviceID: String = "30000000-0000-4000-8000-000000000003",
        pending: Bool = false, publication: String? = nil,
        interruption: DarwinManagedScriptRunLedger.Interruption? = nil
    ) throws -> DarwinManagedScriptRunLedger {
        let binding = try ManagedScriptLedgerIdentity(origin: origin, instanceID: instanceID, deviceID: deviceID)
        let expected = publication ?? publicationID
        if let interruption {
            return DarwinManagedScriptRunLedger(
                directory: path, binding: binding, expectedPublicationID: pending ? nil : expected, interruption: interruption
            )
        }
        if pending { return DarwinManagedScriptRunLedger(directory: path, binding: binding) }
        return DarwinManagedScriptRunLedger(directory: path, binding: binding, expectedPublicationID: expected)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private enum ManagedScriptTestError: Error, Equatable {
    case unavailable
}

private func script(
    _ identity: String, revision: UInt64, schedule: ManagedScriptSchedule, body: String = "exit 0"
) -> ManagedScript {
    ManagedScript(
        identity: identity, revision: revision,
        purpose: .attribute(ManagedScriptAttributeBinding(
            definitionId: "40000000-0000-4000-8000-000000000004", valueType: .string
        )),
        interpreter: .bash, executionContext: .daemonNonRoot, schedule: schedule,
        runLimits: ManagedScriptRunLimits(timeoutMilliseconds: 1_000, outputBytesPerStream: 128), body: body
    )
}

private func adminScript(_ identity: String, context: ManagedScriptExecutionContext) -> ManagedScript {
    ManagedScript(
        identity: identity, revision: 1, purpose: .admin, interpreter: .zsh, executionContext: context,
        schedule: .once, runLimits: ManagedScriptRunLimits(timeoutMilliseconds: 1000, outputBytesPerStream: 128),
        body: "exit 0"
    )
}

private struct ScriptPolicyFixture: Sendable {
    let state: VerifiedPolicyState
    let authority: PolicyBootstrapAuthority
    let envelope: EffectivePolicyEnvelopeV2
}

private func managedScriptPolicy(
    privateKey: P256.Signing.PrivateKey, revision: UInt64
) throws -> ScriptPolicyFixture {
    let openRules = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
    let payload = EffectivePolicyPayloadV2(
        formulae: openRules, casks: openRules, forbiddenLicences: nil, allowedTaps: nil
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(privateKey.publicKey.x963Representation)
    let pinnedTrust = PolicyPinnedTrustV2(
        instanceId: "20000000-0000-4000-8000-000000000002",
        deviceId: "30000000-0000-4000-8000-000000000003",
        policyKeyEpoch: 7,
        policyRootPublicKey: publicKey,
        policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
    )
    var envelope = EffectivePolicyEnvelopeV2(
        instanceId: pinnedTrust.instanceId,
        deviceId: pinnedTrust.deviceId,
        baselineRevision: 11,
        effectiveRevision: revision,
        signingKeyEpoch: pinnedTrust.policyKeyEpoch,
        issuedAt: 1_800_000_000 + revision,
        payload: payload,
        canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: payloadBytes))
        ),
        canonicalPayloadLength: UInt64(payloadBytes.count),
        signatures: [
            EffectivePolicySignatureV2(
                epoch: pinnedTrust.policyKeyEpoch,
                signature: try normalisedSignature(privateKey.signature(for: Data()))
            ),
        ]
    )
    envelope.signatures[0].signature = try normalisedSignature(
        privateKey.signature(for: EffectivePolicyProtocolV2.buildSignedBytes(envelope))
    )
    let state = try VerifiedPolicyStateCodec.makeLastKnownGood(pinnedTrust: pinnedTrust, envelope: envelope)
    return ScriptPolicyFixture(
        state: state,
        authority: PolicyBootstrapAuthority(
            instanceId: pinnedTrust.instanceId,
            deviceId: pinnedTrust.deviceId,
            activeDeviceKeyFingerprint: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                Data(repeating: 0x44, count: EffectivePolicyV2Generated.payloadDigestBytes)
            ),
            deviceAuthorityVersion: 1,
            canonicalOrigin: "https://control.brewmdm.example",
            expectedPolicyKeyEpoch: pinnedTrust.policyKeyEpoch
        ),
        envelope: envelope
    )
}

private func normalisedSignature(_ signature: P256.Signing.ECDSASignature) throws -> String {
    try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(signature.rawRepresentation)
    )
}

private enum Publication: Sendable {
    case beforeReservation, afterReservation, differentDigest
}

/// Each operation reopens the real store. Publish between transactions, never
/// inside a decision. Online tests publish a complete signed v11 envelope.
private actor FixturePolicyStore: PolicyTrustStore {
    @TaskLocal static var inTransaction = false
    nonisolated let authority: PolicyBootstrapAuthority
    private let directory: PrivateDirectory
    private let key: P256.Signing.PrivateKey
    private let publication: Publication?
    private var reads = 0

    init(publication: Publication?) async throws {
        let directory = try PrivateDirectory()
        self.directory = directory
        self.publication = publication
        let key = P256.Signing.PrivateKey()
        self.key = key
        let initial = try managedScriptPolicy(privateKey: key, revision: 13)
        authority = initial.authority
        try await Self.open(directory).transaction { _ in .replace(initial.state, ()) }
    }

    private static func open(_ directory: PrivateDirectory) -> DarwinAtomicPolicyTrustStore {
        DarwinAtomicPolicyTrustStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
    }

    func publishOnline(issued: UInt64, revision: UInt64, recurring: Bool = false, attribute: Bool = false) async throws -> Data {
        let bytes = try ManagedScriptOnlineFixture.response(
            key: key, issued: issued, revision: revision, recurring: recurring, attribute: attribute
        )
        let candidate = try TolerantEffectivePolicyEnvelope.decode(bytes)
        let accepted = try await PolicyTrustManager(store: Self.open(directory)).accept(candidate)
        try #require(accepted == .accepted)
        return bytes
    }

    func publish(revision: UInt64) async throws {
        let next = try managedScriptPolicy(privateKey: key, revision: revision)
        let result = try await PolicyTrustManager(store: Self.open(directory)).accept(next.envelope)
        try #require(result == .accepted)
    }

    func transaction<Result: Sendable>(
        _ body: @Sendable (PolicyTrustStoreRecord) throws -> PolicyTrustStoreMutation<Result>
    ) async throws -> Result {
        reads += 1
        switch (publication, reads) {
        case (.beforeReservation, 2), (.afterReservation, 3):
            try await publish(revision: 14)
        case (.differentDigest, 3):
            let replacement = try managedScriptPolicy(privateKey: P256.Signing.PrivateKey(), revision: 13)
            try await Self.open(directory).transaction { _ in .replace(replacement.state, ()) }
        default: break
        }
        return try await Self.open(directory).transaction { record in
            try Self.$inTransaction.withValue(true) { try body(record) }
        }
    }
}
