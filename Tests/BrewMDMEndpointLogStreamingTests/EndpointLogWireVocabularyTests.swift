import BrewMDMDeviceIdentity
import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

// The device origin validates every streamed record against the closed
// vocabulary in the pinned protocol schema and refuses the whole batch for one
// value outside it. These tests read that schema, not a copy of it.

@Test("post-enrolment refusals reach the device origin inside the pinned vocabulary")
func postEnrolmentRefusalsStayInsidePinnedVocabulary() async throws {
    let vocabulary = try PinnedEndpointLogVocabulary.load()
    let box = try EndpointLogStreamOutbox(
        location: try vocabularyTestDirectory().appendingPathComponent("outbox.json"),
        signingKey: VocabularyTestKey()
    )
    try await box.apply(
        configuration: .init(state: .enabled, issuedAt: 1, expiresAt: 1_000, retentionClass: .diagnostic),
        now: 1
    )
    let refusals: [BrewMDMEndpointLogRecord] = [
        .init(component: .daemon, event: .daemonStarted),
        .init(component: .daemon, event: .policyConverged, cause: .noPolicyAssigned),
        .init(component: .daemon, event: .endpointUpdatePollFailed, stage: .resolve, cause: .resolveContentTypeMismatch),
        .init(component: .daemon, event: .endpointUpdatePollFailed, stage: .resolve, cause: .resolveWireContract),
        .init(component: .daemon, event: .dependencyEdgesPublicationFailed, cause: .dependencyCommandFailed),
        .init(component: .daemon, event: .dependencyEdgesPublicationFailed, cause: .invalidDependencyOutput),
        .init(component: .daemon, event: .dependencyEdgesPublicationFailed, cause: .dependencyPackageLimitExceeded),
        .init(component: .daemon, event: .dependencyEdgesPublicationFailed, cause: .invalidDependencyReport),
        .init(component: .daemon, event: .inventoryCollectionFailed, cause: .invalidInventorySourceDiagnostic("Bad Formula")),
        .init(component: .daemon, event: .enrollmentRefused, stage: .deviceIdentity, cause: .enrollmentActiveNameConflict),
    ]
    for (offset, refusal) in refusals.enumerated() {
        try await box.record(refusal, atUnixNanoseconds: UInt64(offset + 1), now: 1)
    }

    let batch = try #require(await box.pendingBatch(now: 1))
    let envelope = try JSONDecoder().decode(EndpointLogBatchEnvelopeV1.self, from: gunzip(batch.requestBytes))
    let records = envelope.resourceLogs.flatMap(\.scopeLogs).flatMap(\.logRecords)
    for record in records {
        #expect(vocabulary.admits(record), "outside the pinned vocabulary: \(record.attributes)")
    }
    #expect(records.map({ WireLine($0) }) == [
        WireLine(event: "daemon-started"),
        WireLine(event: "policy-converged"),
        WireLine(event: "endpoint-update-poll-failed", stage: "resolve", cause: "invalid-response"),
        WireLine(event: "endpoint-update-poll-failed", stage: "resolve", cause: "invalid-response"),
        WireLine(event: "dependency-edges-publication-failed", cause: "inventory-command-failed"),
        WireLine(event: "dependency-edges-publication-failed", cause: "invalid-inventory-source"),
        WireLine(event: "dependency-edges-publication-failed", cause: "request-too-large"),
        WireLine(event: "dependency-edges-publication-failed", cause: "invalid-report"),
        WireLine(event: "inventory-collection-failed", cause: "invalid-inventory-source"),
        WireLine(event: "enrollment-refused", cause: "enrollment-failed"),
    ])
    #expect(try await box.losses().isEmpty)
}

@Test("the containment buffer signs only the bounded local command tuple and retries the same batch")
func signedLocalHomebrewOutcomesPreserveCommandKind() async throws {
    let directory = try vocabularyTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let location = directory.appendingPathComponent("outbox.json")
    let key = VocabularyTestKey()
    let box = try EndpointLogStreamOutbox(location: location, signingKey: key)
    try await box.apply(
        configuration: .init(state: .enabled, issuedAt: 1, expiresAt: 1_000, retentionClass: .diagnostic),
        now: 1
    )
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: nil,
        recorderFactory: {
            try EndpointLogStreamOutbox.makeRecorder(location: location, now: { 1 }, unixNanoseconds: { 1 })
        },
        retryPolicy: .controlled(maximumAttempts: 3, wallClockBudget: .seconds(2), attemptTimeout: .seconds(1)),
        unixNanoseconds: { 1 }
    )
    let denial = BrewMDMEndpointLogRecord(
        component: .containment, event: .containmentTerminal, stage: .admission,
        disposition: .denied, localCommand: .update
    )
    #expect(denial.message == "event=containment-terminal stage=admission disposition=denied local-command=update")
    buffer.record(.init(
        component: .containment, event: .containmentTerminal, disposition: .executedContained,
        localCommand: .update, digest: "fixture-digest", packageIdentifier: "fixture-package"
    ))
    buffer.record(.init(component: .containment, event: .containmentTerminal, disposition: .completed, localCommand: .upgradeAll))
    buffer.record(denial)
    buffer.record(.init(component: .containment, event: .containmentTerminal, stage: .admission, disposition: .denied, localCommand: .upgradeAll))
    buffer.record(.init(component: .containment, event: .containmentTerminal, disposition: .reportPending, localCommand: .upgrade))
    buffer.record(.init(component: .containment, event: .containmentTerminal, disposition: .targetDenied, localCommand: .install))
    buffer.record(.init(component: .containment, event: .containmentTerminal, disposition: .executionFailedContained, localCommand: .uninstall))
    await buffer.flush()

    let batch = try #require(await box.pendingBatch(now: 1))
    let envelope = try JSONDecoder().decode(EndpointLogBatchEnvelopeV1.self, from: gunzip(batch.requestBytes))
    let records = envelope.resourceLogs.flatMap(\.scopeLogs).flatMap(\.logRecords)
    #expect(records.allSatisfy { $0.severityNumber == 9 && $0.severityText == "INFO" })
    let expected = [
        ["disposition=executed-contained", "local-command=update"],
        ["disposition=completed", "local-command=upgrade-all"],
        ["stage=admission", "disposition=denied", "local-command=update"],
        ["stage=admission", "disposition=denied", "local-command=upgrade-all"],
        ["disposition=report-pending", "local-command=upgrade"],
        ["disposition=target-denied", "local-command=install"],
        ["disposition=execution-failed-contained", "local-command=uninstall"],
    ].map { fields in
        (["component=containment", "event=containment-terminal"] + fields).map { "brewmdm.\($0)" }
    }
    #expect(localOutcomeAttributes(records) == expected, "signed containment batch must include the qualified local command kinds")
    #expect(try await box.losses().isEmpty)

    try await box.apply(outcome: .transportRetrying)
    let restarted = try EndpointLogStreamOutbox(location: location, signingKey: key)
    #expect(try await restarted.pendingBatch(now: 2) == batch)
    try await restarted.apply(outcome: .replayed(
        batchID: batch.batchID, firstSequence: batch.firstSequence, lastSequence: batch.lastSequence
    ))
    #expect(try await restarted.pendingBatch(now: 3) == nil)
}

@Test("scheduled and unqualified terminal records keep their original diagnostic attributes")
func unqualifiedLocalHomebrewRecordsStayDiagnostic() async throws {
    let vocabulary = try PinnedEndpointLogVocabulary.load()
    let directory = try vocabularyTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let box = try EndpointLogStreamOutbox(location: directory.appendingPathComponent("outbox.json"), signingKey: VocabularyTestKey())
    try await box.apply(
        configuration: .init(state: .enabled, issuedAt: 1, expiresAt: 1_000, retentionClass: .diagnostic),
        now: 1
    )
    let sources: [BrewMDMEndpointLogRecord] = [
        .init(component: .containment, event: .containmentTerminal, disposition: .executedContained),
        .init(component: .containment, event: .containmentStarted, disposition: .executedContained, localCommand: .update),
        .init(component: .daemon, event: .containmentTerminal, disposition: .executedContained, localCommand: .update),
        .init(component: .containment, event: .containmentTerminal, disposition: .completed, localCommand: .update),
        .init(component: .containment, event: .containmentTerminal, disposition: .denied, localCommand: .update),
        .init(component: .containment, event: .containmentTerminal, stage: .resolve, disposition: .denied, localCommand: .update),
        .init(component: .containment, event: .containmentTerminal, stage: .deviceIdentity, disposition: .executedContained, localCommand: .update),
        .init(component: .containment, event: .containmentTerminal, cause: .concurrentRun, disposition: .executedContained, localCommand: .update),
        .init(component: .containment, event: .containmentTerminal, disposition: .failed, localCommand: .update),
        .init(component: .containment, event: .containmentTerminal, localCommand: .update),
    ]
    for (offset, source) in sources.enumerated() {
        try await box.record(source, atUnixNanoseconds: UInt64(offset + 1), now: 1)
    }
    let batch = try #require(await box.pendingBatch(now: 1))
    let envelope = try JSONDecoder().decode(EndpointLogBatchEnvelopeV1.self, from: gunzip(batch.requestBytes))
    let records = envelope.resourceLogs.flatMap(\.scopeLogs).flatMap(\.logRecords)
    let terminal = ["component=containment", "event=containment-terminal"]
    let expected = [
        terminal + ["disposition=executed-contained"],
        ["component=containment", "event=containment-started", "disposition=executed-contained"],
        ["component=daemon", "event=containment-terminal", "disposition=executed-contained"],
        terminal + ["disposition=completed"],
        terminal + ["disposition=denied"],
        terminal + ["stage=resolve", "disposition=denied"],
        terminal + ["disposition=executed-contained"],
        terminal + ["cause=concurrent-run", "disposition=executed-contained"],
        terminal + ["disposition=failed"],
        terminal,
    ].map { $0.map { "brewmdm.\($0)" } }
    #expect(localOutcomeAttributes(records) == expected)
    #expect(records.allSatisfy { vocabulary.admits($0) })
    #expect(try await box.losses().isEmpty)
}

@Test("the durable containment retry cannot replace one local command with another")
func localHomebrewContainmentRetryRejectsChangedCommandKind() async throws {
    let directory = try vocabularyTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let box = try EndpointLogStreamOutbox(location: directory.appendingPathComponent("outbox.json"), signingKey: VocabularyTestKey())
    try await box.apply(
        configuration: .init(state: .enabled, issuedAt: 1, expiresAt: 1_000, retentionClass: .diagnostic),
        now: 1
    )
    let id = UUID()
    func operation(_ command: BrewMDMEndpointLogLocalCommand) -> ContainmentEndpointLogOperation {
        .init(
            id: id,
            records: [.init(component: .containment, event: .containmentTerminal, stage: .admission,
                            disposition: .denied, localCommand: command)],
            losses: [], firstObservedAtUnixNanoseconds: 1, lastObservedAtUnixNanoseconds: 1
        )
    }
    try await box.recordContainment(operation(.update), atUnixNanoseconds: 1, now: 1)
    try await box.recordContainment(operation(.update), atUnixNanoseconds: 1, now: 1)
    await #expect(throws: EndpointLogStreamError.persistence) {
        try await box.recordContainment(operation(.upgradeAll), atUnixNanoseconds: 1, now: 1)
    }
    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.losses().isEmpty)
}

private func localOutcomeAttributes(_ records: [EndpointLogRecordV1]) -> [[String]] {
    records.map { record in
        record.attributes.map { "\($0.key)=\($0.value.stringValue)" }
    }
}

@Test("an event the device origin cannot accept is counted as an invalid record, not sent")
func unrepresentableEventIsCountedAsInvalidRecord() async throws {
    let vocabulary = try PinnedEndpointLogVocabulary.load()
    let box = try EndpointLogStreamOutbox(
        location: try vocabularyTestDirectory().appendingPathComponent("outbox.json"),
        signingKey: VocabularyTestKey()
    )
    try await box.apply(
        configuration: .init(state: .enabled, issuedAt: 1, expiresAt: 1_000, retentionClass: .diagnostic),
        now: 1
    )
    try await box.record(.init(component: .daemon, event: .daemonStarted), atUnixNanoseconds: 1, now: 1)
    try await box.record(
        .init(component: .daemon, event: .commandObservationSocketBindFailed),
        atUnixNanoseconds: 2,
        now: 1
    )
    try await box.record(
        .init(component: .daemon, event: .operationRecoveryRefused, cause: .unsupportedRecoveryVersion),
        atUnixNanoseconds: 3,
        now: 1
    )

    #expect(try await box.retainedRecordCount() == 1)
    let losses = try await box.losses()
    #expect(losses == [.init(firstSequence: "2", lastSequence: "3", severity: .error, reason: .recordInvalid)])
    let batch = try #require(await box.pendingBatch(now: 1))
    let envelope = try JSONDecoder().decode(EndpointLogBatchEnvelopeV1.self, from: gunzip(batch.requestBytes))
    let records = envelope.resourceLogs.flatMap(\.scopeLogs).flatMap(\.logRecords)
    #expect(records.map({ WireLine($0) }) == [WireLine(event: "daemon-started")])
    #expect(records.allSatisfy({ vocabulary.admits($0) }))
}

@Test("a containment record the device origin cannot accept is counted as an invalid record")
func containmentUnrepresentableRecordIsCountedAsInvalidRecord() async throws {
    let box = try EndpointLogStreamOutbox(
        location: try vocabularyTestDirectory().appendingPathComponent("outbox.json"),
        signingKey: VocabularyTestKey()
    )
    try await box.apply(
        configuration: .init(state: .enabled, issuedAt: 1, expiresAt: 1_000, retentionClass: .diagnostic),
        now: 1
    )
    try await box.recordContainment(
        .init(
            id: UUID(),
            records: [
                .init(component: .containment, event: .containmentStarted),
                .init(component: .containment, event: .commandObservationSocketBindFailed),
            ],
            losses: [],
            firstObservedAtUnixNanoseconds: 1,
            lastObservedAtUnixNanoseconds: 2
        ),
        atUnixNanoseconds: 3,
        now: 1
    )

    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.losses() == [.init(firstSequence: "2", lastSequence: "2", severity: .error, reason: .recordInvalid)])
}

@Test("the stream's wire vocabulary is exactly the pinned schema's")
func wireVocabularyMatchesPinnedSchema() throws {
    let vocabulary = try PinnedEndpointLogVocabulary.load()
    #expect(Set(EndpointLogWireCause.allCases.map(\.rawValue)) == vocabulary.causes)
    #expect(Set(EndpointLogWireStage.allCases.map(\.rawValue)) == vocabulary.stages)
    #expect(Set(EndpointLogWireDisposition.allCases.map(\.rawValue)) == vocabulary.dispositions)
    let levels: [(String, BrewMDMEndpointLogLevel)] = [("DEBUG", .debug), ("INFO", .info), ("ERROR", .error)]
    for (severityText, level) in levels {
        let events = Set(EndpointLogWireEvent.allCases.filter { $0.level == level }.map(\.rawValue))
        #expect(events == vocabulary.eventsBySeverityText[severityText], "\(severityText)")
    }
    #expect(endpointLogWireCause(.httpStatus(503)) == "http-503")
    #expect(endpointLogWireCause(.httpStatus(42)) == "unclassified")
    #expect(vocabulary.admitsCause(endpointLogWireCause(.httpStatus(599))))
}

private struct WireLine: Equatable, CustomStringConvertible {
    var event: String?
    var stage: String?
    var cause: String?

    init(event: String, stage: String? = nil, cause: String? = nil) {
        self.event = event
        self.stage = stage
        self.cause = cause
    }

    init(_ record: EndpointLogRecordV1) {
        func value(_ key: String) -> String? {
            record.attributes.first { $0.key == key }?.value.stringValue
        }
        event = value("brewmdm.event")
        stage = value("brewmdm.stage")
        cause = value("brewmdm.cause")
    }

    var description: String { "\(event ?? "-")/\(stage ?? "-")/\(cause ?? "-")" }
}

/// The closed record vocabulary of the pinned `endpoint-log-batch.v1` schema.
struct PinnedEndpointLogVocabulary {
    let components: Set<String>
    let eventsBySeverityText: [String: Set<String>]
    let stages: Set<String>
    let causes: Set<String>
    let dispositions: Set<String>

    static func load() throws -> Self {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let protocolRoot = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
            .map { URL(fileURLWithPath: $0) }
            ?? repository.appendingPathComponent(".build/checkouts/brewmdm-protocol")
        let url = protocolRoot.appendingPathComponent("schema/endpoint-log-batch.v1.schema.json")
        let schema = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let definitions = try #require(schema["$defs"] as? [String: Any])

        func stringValue(_ definition: String) throws -> [String: Any] {
            let object = try #require(definitions[definition] as? [String: Any])
            let properties = try #require(object["properties"] as? [String: Any])
            let value = try #require(properties["value"] as? [String: Any])
            let valueProperties = try #require(value["properties"] as? [String: Any])
            return try #require(valueProperties["stringValue"] as? [String: Any])
        }
        func enumeration(_ object: [String: Any]) throws -> Set<String> {
            let values = try #require(object["enum"] as? [String])
            return Set(values)
        }
        let causeAlternatives = try #require(try stringValue("causeAttribute")["anyOf"] as? [[String: Any]])
        return try Self(
            components: enumeration(stringValue("componentAttribute")),
            eventsBySeverityText: [
                "DEBUG": enumeration(stringValue("debugEventAttribute")),
                "INFO": enumeration(stringValue("infoEventAttribute")),
                "ERROR": enumeration(stringValue("errorEventAttribute")),
            ],
            stages: enumeration(stringValue("stageAttribute")),
            causes: enumeration(try #require(causeAlternatives.first)),
            dispositions: enumeration(stringValue("dispositionAttribute"))
        )
    }

    /// `http-100` to `http-599`, the schema's one patterned cause.
    func admitsCause(_ value: String) -> Bool {
        if causes.contains(value) { return true }
        guard value.hasPrefix("http-") else { return false }
        let digits = Array(value.dropFirst(5).utf8)
        return digits.count == 3
            && (UInt8(ascii: "1") ... UInt8(ascii: "5")).contains(digits[0])
            && digits.dropFirst().allSatisfy { (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }
    }

    func admits(_ record: EndpointLogRecordV1) -> Bool {
        guard let events = eventsBySeverityText[record.severityText] else { return false }
        let order = ["brewmdm.component", "brewmdm.event", "brewmdm.stage", "brewmdm.cause", "brewmdm.disposition"]
        let keys = record.attributes.map(\.key)
        guard keys.count >= 2, keys[0] == order[0], keys[1] == order[1],
              keys == order.filter({ keys.contains($0) })
        else { return false }
        return record.attributes.allSatisfy { attribute in
            let value = attribute.value.stringValue
            return switch attribute.key {
            case "brewmdm.component": components.contains(value)
            case "brewmdm.event": events.contains(value)
            case "brewmdm.stage": stages.contains(value)
            case "brewmdm.cause": admitsCause(value)
            case "brewmdm.disposition": dispositions.contains(value)
            default: false
            }
        }
    }
}

private func vocabularyTestDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: S_IRWXU]
    )
    return directory
}

private actor VocabularyTestKey: DeviceIdentitySigningKey {
    nonisolated let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
    func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}
