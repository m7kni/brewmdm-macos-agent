import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import zlib

package enum EndpointLogStreamStatus: Equatable, Sendable {
    case disabled
    case enabled(until: UInt64)
    case expired(at: UInt64)
}

package enum EndpointLogStreamError: Error, Equatable, Sendable {
    case invalidConfiguration
    case inactiveStream
    case persistence
    case lockContended
    case batchStructureExceeded
    case signingUnavailable
}

package struct ContainmentEndpointLogLoss: Equatable, Sendable {
    package let source: BrewMDMEndpointLogRecord
    package let count: UInt64

    package init(source: BrewMDMEndpointLogRecord, count: UInt64) {
        self.source = source
        self.count = count
    }
}

package struct ContainmentEndpointLogDiscardMarker: Codable, Equatable, Sendable {
    package let operationID: UUID
    package let recordCount: UInt64
    package let firstObservedAtUnixNanoseconds: UInt64
    package let lastObservedAtUnixNanoseconds: UInt64
}

package struct ContainmentEndpointLogOperation: Equatable, Sendable {
    package let id: UUID
    package let records: [BrewMDMEndpointLogRecord]
    package let losses: [ContainmentEndpointLogLoss]
    package let firstObservedAtUnixNanoseconds: UInt64
    package let lastObservedAtUnixNanoseconds: UInt64

    package init(
        id: UUID,
        records: [BrewMDMEndpointLogRecord],
        losses: [ContainmentEndpointLogLoss],
        firstObservedAtUnixNanoseconds: UInt64,
        lastObservedAtUnixNanoseconds: UInt64
    ) {
        self.id = id
        self.records = records
        self.losses = losses
        self.firstObservedAtUnixNanoseconds = firstObservedAtUnixNanoseconds
        self.lastObservedAtUnixNanoseconds = lastObservedAtUnixNanoseconds
    }

    package var discardMarker: ContainmentEndpointLogDiscardMarker {
        let overflow = losses.reduce(UInt64(0)) { partial, loss in
            partial.addingReportingOverflow(loss.count).overflow
                ? UInt64.max
                : partial + loss.count
        }
        let recordCount = UInt64(records.count).addingReportingOverflow(overflow)
        return .init(
            operationID: id,
            recordCount: recordCount.overflow ? UInt64.max : recordCount.partialValue,
            firstObservedAtUnixNanoseconds: firstObservedAtUnixNanoseconds,
            lastObservedAtUnixNanoseconds: lastObservedAtUnixNanoseconds
        )
    }
}

/// Narrow file-operation seams used by the persistence tests. Production
/// construction supplies the descriptor-relative Darwin operations below;
/// tests can fail one operation before an atomic publish without weakening the
/// store's safety checks.
package struct EndpointLogStreamFileOperations: Sendable {
    package let write: @Sendable (Data, Int32) throws -> Void
    package let rename: @Sendable (Int32, String, Int32, String) -> Int32
    package let lock: @Sendable (Int32) -> Int32
    package let fsync: @Sendable (Int32) -> Int32
    package let gzip: @Sendable (Data) throws -> Data

    package init(
        write: @escaping @Sendable (Data, Int32) throws -> Void,
        rename: @escaping @Sendable (Int32, String, Int32, String) -> Int32,
        lock: @escaping @Sendable (Int32) -> Int32,
        fsync: @escaping @Sendable (Int32) -> Int32,
        gzip: (@Sendable (Data) throws -> Data)? = nil
    ) {
        self.write = write
        self.rename = rename
        self.lock = lock
        self.fsync = fsync
        self.gzip = gzip ?? { try gzipEndpointLogData($0) }
    }
}

package struct EndpointLogStreamDeliveryHealth: Equatable, Sendable {
    package let state: EndpointLogDeliveryHealthStateV1
    package let lastAcknowledgedSequence: UInt64
}

/// A complete immutable transport body, plus the metadata a transport needs to
/// validate a receipt without decoding the gzip request body.
package struct EndpointLogPendingBatch: Equatable, Sendable {
    package let requestBytes: Data
    package let batchID: String
    package let firstSequence: UInt64
    package let lastSequence: UInt64
    package let recordCount: UInt64
    package let lossIntervals: [EndpointLogLossIntervalV1]
}

/// Root-owned transport translates its concrete session/HTTP outcomes into
/// these core outcomes. This target has no session, origin, credential, or
/// retry schedule state.
package enum EndpointLogBatchOutcome: Equatable, Sendable {
    case accepted(batchID: String, firstSequence: UInt64, lastSequence: UInt64)
    case replayed(batchID: String, firstSequence: UInt64, lastSequence: UInt64)
    case authenticationUnavailable
    case transportRetrying
    case terminalRefusal
}

/// The containment composition receives this record-only seam. It cannot
/// configure, batch, sign, inspect a pending batch, or acknowledge delivery.
package protocol EndpointLogStreamRecording: Sendable {
    func record(_ source: BrewMDMEndpointLogRecord) async throws
    func recordLoss(_ source: BrewMDMEndpointLogRecord) async throws
    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) async throws
    /// Records a containment operation. Durable marker-first admission is a
    /// contract of `EndpointLogStreamRecorder`, not of every conforming test
    /// double or this generic recording seam.
    func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws
    func recordContainment(
        _ operation: ContainmentEndpointLogOperation,
        markerInstalled: @escaping @Sendable () -> Void
    ) async throws
}

package extension EndpointLogStreamRecording {
    /// Non-durable convenience for test doubles that have no containment
    /// transaction. It records the operation sequentially and does not make
    /// a marker-first durability promise.
    func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws {
        for record in operation.records { try await self.record(record) }
        for loss in operation.losses {
            try await recordLoss(loss.source, count: loss.count)
        }
    }

    func recordContainment(
        _ operation: ContainmentEndpointLogOperation,
        markerInstalled: @escaping @Sendable () -> Void
    ) async throws {
        try await recordContainment(operation)
        markerInstalled()
    }

}

package struct EndpointLogStreamRecorder: EndpointLogStreamRecording, Sendable {
    private let outbox: EndpointLogStreamOutbox
    private let now: @Sendable () -> UInt64
    private let unixNanoseconds: @Sendable () -> UInt64

    init(
        outbox: EndpointLogStreamOutbox,
        now: @escaping @Sendable () -> UInt64,
        unixNanoseconds: @escaping @Sendable () -> UInt64
    ) {
        self.outbox = outbox
        self.now = now
        self.unixNanoseconds = unixNanoseconds
    }

    package func record(_ source: BrewMDMEndpointLogRecord) async throws {
        try await outbox.record(source, atUnixNanoseconds: unixNanoseconds(), now: now())
    }

    package func recordLoss(_ source: BrewMDMEndpointLogRecord) async throws {
        try await outbox.recordLoss(source.level, now: now())
    }

    package func recordLoss(
        _ source: BrewMDMEndpointLogRecord,
        count: UInt64
    ) async throws {
        try await outbox.recordLoss(source.level, count: count, now: now())
    }

    package func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws {
        try await recordContainment(operation, markerInstalled: {})
    }

    /// Atomically installs `operation.discardMarker` before cancellable record
    /// replacement. A return means either the records or that marker is
    /// durable; a throw after admission leaves the marker durable.
    package func recordContainment(
        _ operation: ContainmentEndpointLogOperation,
        markerInstalled: @escaping @Sendable () -> Void
    ) async throws {
        try await outbox.recordContainment(
            operation,
            markerInstalled: markerInstalled,
            atUnixNanoseconds: unixNanoseconds(),
            now: now()
        )
    }

}

// A durable transaction may block in a synchronous write or fsync. Keep
// each outbox serial without occupying the cooperative pool that also runs
// the caller's timeout and the other outboxes.
private final class EndpointLogStoreExecutor: SerialExecutor {
    private let queue = DispatchQueue(label: "app.brewmdm.endpoint-log-store")

    func enqueue(_ job: consuming ExecutorJob) {
        let scheduled = UnownedJob(job)
        queue.async { scheduled.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }
}

package actor EndpointLogStreamOutbox {
    private nonisolated let executor = EndpointLogStoreExecutor()
    package nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private struct StoredRecord: Codable, Sendable, Equatable {
        var sequence: UInt64
        var severity: EndpointLogSeverityV1
        var record: EndpointLogRecordV1
        var acceptedAt: UInt64
    }

    private struct StoredLoss: Codable, Sendable, Equatable {
        var identifier: UUID
        var interval: EndpointLogLossIntervalV1
        var containmentOperationID: UUID?
    }

    private struct StoredContainmentOperation: Codable, Sendable, Equatable {
        enum Representation: String, Codable, Sendable {
            case loss
            case records
        }

        var identifier: UUID
        var representation: Representation
        var firstSequence: UInt64
        var recordCount: UInt64
        var bufferedRecordCount: UInt64
        var payloadSha256: String?
        var firstObservedAtUnixNanoseconds: UInt64
        var lastObservedAtUnixNanoseconds: UInt64
    }

    private struct ContainmentOperationPayload: Encodable {
        struct Record: Encodable {
            let severity: EndpointLogSeverityV1
            let attributes: [EndpointLogAttributeV1]
        }

        struct Loss: Encodable {
            let severity: EndpointLogSeverityV1
            let count: UInt64
        }

        let records: [Record]
        let losses: [Loss]
    }

    private struct StoredBatch: Codable, Sendable {
        var batchID: String
        var firstSequence: UInt64
        var lastSequence: UInt64
        var recordSequences: [UInt64]
        var lossSnapshot: [StoredLoss]
        var requestBytes: Data
        var createdAt: UInt64
    }

    private struct StoredSigning: Codable, Sendable, Equatable {
        var firstSequence: UInt64
        var recordSequences: [UInt64]
        var lossSnapshot: [StoredLoss]
        var createdAt: UInt64
    }

    private struct AcknowledgedBatch: Codable, Sendable, Equatable {
        var batchID: String
        var firstSequence: UInt64
        var lastSequence: UInt64
    }

    private struct State: Codable, Sendable {
        var configuration: EndpointLogStreamConfigurationV1?
        var nextSequence: UInt64 = 1
        var records: [StoredRecord] = []
        var losses: [StoredLoss] = []
        // A loss arriving while every ledger entry belongs to an in-flight
        // batch cannot mutate that frozen snapshot. Keep the new accounting
        // durably local until the batch is acknowledged, then promote it.
        var deferredLosses: [StoredLoss]?
        // This reservation is persisted before asynchronous signing releases
        // the actor, making its loss identity immutable for acknowledgement.
        var signing: StoredSigning?
        var batch: StoredBatch?
        var lastAcknowledgedBatch: AcknowledgedBatch?
        var lastAcknowledgedSequence: UInt64 = 0
        var health: EndpointLogDeliveryHealthStateV1 = .healthy
        // Optional keeps stores written before bounded containment admission
        // decode-compatible. Loss operations remain until their loss interval
        // is acknowledged; record receipts are a short idempotency window.
        var containmentOperations: [StoredContainmentOperation]?
    }

    private let location: URL
    private let signingKey: (any DeviceIdentitySigningKey)?
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let fileOperations: EndpointLogStreamFileOperations

    package init(location: URL, signingKey: any DeviceIdentitySigningKey) throws {
        try self.init(
            location: location,
            optionalSigningKey: signingKey,
            fileOperations: Self.productionFileOperations(fsyncCall: { Darwin.fsync($0) })
        )
    }

    package init(
        location: URL,
        signingKey: any DeviceIdentitySigningKey,
        fsyncCall: @escaping @Sendable (Int32) -> Int32
    ) throws {
        try self.init(
            location: location,
            optionalSigningKey: signingKey,
            fileOperations: Self.productionFileOperations(fsyncCall: fsyncCall)
        )
    }

    package init(
        location: URL,
        signingKey: any DeviceIdentitySigningKey,
        fileOperations: EndpointLogStreamFileOperations
    ) throws {
        try self.init(
            location: location,
            optionalSigningKey: signingKey,
            fileOperations: fileOperations
        )
    }

    private init(
        location: URL,
        optionalSigningKey: (any DeviceIdentitySigningKey)?,
        fileOperations: EndpointLogStreamFileOperations
    ) throws {
        self.location = location
        self.signingKey = optionalSigningKey
        self.fileOperations = fileOperations
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
        try Self.withLockedState(
            location: location,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID,
            fileOperations: fileOperations
        ) { lockedState in
            guard optionalSigningKey != nil, lockedState.value.signing != nil else { return }
            var recovered = lockedState.value
            recovered.signing = nil
            try Self.persist(
                recovered,
                location: location,
                directoryDescriptor: lockedState.directoryDescriptor,
                expectedOwnerID: expectedOwnerID,
                expectedGroupID: expectedGroupID,
                fileOperations: fileOperations
            )
        }
    }

    private static func productionFileOperations(
        fsyncCall: @escaping @Sendable (Int32) -> Int32
    ) -> EndpointLogStreamFileOperations {
        .init(
            write: { data, descriptor in
                try writeEndpointLogData(data, to: descriptor)
            },
            rename: { fromDirectory, fromName, toDirectory, toName in
                renameat(fromDirectory, fromName, toDirectory, toName)
            },
            lock: { descriptor in
                flock(descriptor, LOCK_EX | LOCK_NB)
            },
            fsync: fsyncCall
        )
    }

    /// A short-lived producer receives only the record capability and does not
    /// load or hold the device signing key. The daemon separately constructs
    /// the signing-capable outbox over the same locked store.
    package static func makeRecorder(
        location: URL,
        now: @escaping @Sendable () -> UInt64,
        unixNanoseconds: @escaping @Sendable () -> UInt64
    ) throws -> any EndpointLogStreamRecording {
        let outbox = try EndpointLogStreamOutbox(
            location: location,
            optionalSigningKey: nil,
            fileOperations: Self.productionFileOperations(fsyncCall: { Darwin.fsync($0) })
        )
        return EndpointLogStreamRecorder(
            outbox: outbox,
            now: now,
            unixNanoseconds: unixNanoseconds
        )
    }

    package func apply(
        configuration: EndpointLogStreamConfigurationV1,
        now: UInt64
    ) throws {
        guard Self.valid(configuration) else { throw EndpointLogStreamError.invalidConfiguration }
        try mutate { state in
            state.configuration = configuration
            if configuration.state == .disabled || configuration.expiresAt <= now {
                discardDiagnosticPayloads(from: &state, reason: .authorizationExpired)
            }
            compactLossLedger(&state)
        }
    }

    /// The daemon creates this capability and passes only the protocol to
    /// containment. Constructing it does not disclose the outbox itself.
    package func makeRecorder(
        now: @escaping @Sendable () -> UInt64,
        unixNanoseconds: @escaping @Sendable () -> UInt64
    ) -> any EndpointLogStreamRecording {
        return EndpointLogStreamRecorder(
            outbox: self,
            now: now,
            unixNanoseconds: unixNanoseconds
        )
    }

    package func status(now: UInt64) throws -> EndpointLogStreamStatus {
        try mutate { state in
            guard let configuration = state.configuration else { return .disabled }
            guard configuration.state == .enabled else { return .disabled }
            guard configuration.expiresAt > now else {
                discardDiagnosticPayloads(from: &state, reason: .authorizationExpired)
                return .expired(at: configuration.expiresAt)
            }
            return .enabled(until: configuration.expiresAt)
        }
    }

    /// A configuration becomes verified only after the outbox persists the
    /// authenticated document. This lets the daemon keep its known status on
    /// a later refresh failure without treating a first failed refresh as a
    /// verified policy disablement.
    package func hasVerifiedConfiguration() throws -> Bool {
        try inspect { $0.configuration != nil }
    }

    /// Copies only the frozen closed vocabulary. Rich local-only fields never
    /// reach persisted state or the request body, and a record the device
    /// origin cannot accept is counted as a `record-invalid` loss.
    package func record(
        _ source: BrewMDMEndpointLogRecord,
        atUnixNanoseconds time: UInt64,
        now: UInt64
    ) throws {
        guard source.component != .rootHelper else { return }
        try recordIfActive(now: now) { state in
            guard state.nextSequence < UInt64.max else { throw EndpointLogStreamError.persistence }
            guard let wire = EndpointLogWireRecord(source) else {
                appendLoss(
                    firstSequence: state.nextSequence,
                    lastSequence: state.nextSequence,
                    severity: severity(source.level),
                    reason: .recordInvalid,
                    to: &state
                )
                state.nextSequence += 1
                return
            }
            let item = StoredRecord(
                sequence: state.nextSequence,
                severity: severity(source.level),
                record: EndpointLogRecordV1(
                    timeUnixNano: String(time),
                    severityNumber: severityNumber(source.level),
                    severityText: severityText(source.level),
                    attributes: attributes(wire)
                ),
                acceptedAt: now
            )
            state.nextSequence += 1
            if try encoded(item).count > EndpointLogStreamLimitsV1.batchBytes {
                appendLoss(for: item, reason: .recordOversize, to: &state)
            } else {
                state.records.append(item)
                if evictUntilWithinLimits(&state) {
                    state.health = .backpressure
                }
            }
            compactLossLedger(&state)
        }
    }

    package func recordLoss(
        _ level: BrewMDMEndpointLogLevel,
        count: UInt64 = 1,
        now: UInt64
    ) throws {
        guard count > 0 else { return }
        try recordIfActive(now: now) { state in
            let next = state.nextSequence.addingReportingOverflow(count)
            guard !next.overflow else { throw EndpointLogStreamError.persistence }
            let firstSequence = state.nextSequence
            let lastSequence = next.partialValue - 1
            state.nextSequence = next.partialValue
            appendLoss(
                firstSequence: firstSequence,
                lastSequence: lastSequence,
                severity: severity(level),
                reason: .bufferPressure,
                to: &state
            )
            state.health = .backpressure
            compactLossLedger(&state)
        }
    }

    /// Atomically chooses one durable representation for a containment flush.
    /// The first commit reserves the whole sequence range as a structured loss
    /// marker. The second commit replaces that marker with records plus the
    /// already-counted overflow. If replacement is interrupted, reload sees
    /// exactly one side of the rename and the stable operation id reconciles it.
    package func recordContainment(
        _ operation: ContainmentEndpointLogOperation,
        markerInstalled: @escaping @Sendable () -> Void = {},
        atUnixNanoseconds time: UInt64,
        now: UInt64
    ) throws {
        // A rename made visible by reload is not a durability acknowledgement:
        // the directory fsync can still have failed. A later retry may reload
        // the marker, but it must complete a new persist before acknowledging.
        try prepareContainmentMarker(operation, now: now)
        markerInstalled()
        try Task.checkCancellation()

        do {
            try commitContainmentRecords(operation, atUnixNanoseconds: time, now: now)
        } catch {
            guard let stored = try storedContainmentOperation(operation.id),
                  stored.representation == .records,
                  containmentOperation(stored, matches: operation)
            else { throw error }
        }
    }

    package func containmentDiscardMarkers() throws -> [ContainmentEndpointLogDiscardMarker] {
        let primary: [ContainmentEndpointLogDiscardMarker] = try inspect { state in
            (state.containmentOperations ?? []).compactMap { operation in
                guard operation.representation == .loss else { return nil }
                return .init(
                    operationID: operation.identifier,
                    recordCount: operation.recordCount,
                    firstObservedAtUnixNanoseconds: operation.firstObservedAtUnixNanoseconds,
                    lastObservedAtUnixNanoseconds: operation.lastObservedAtUnixNanoseconds
                )
            }
        }
        return primary
    }

    private func prepareContainmentMarker(
        _ operation: ContainmentEndpointLogOperation,
        now: UInt64
    ) throws {
        try mutate { state in
            guard active(state.configuration, now: now) else {
                throw EndpointLogStreamError.inactiveStream
            }
            if let existing = (state.containmentOperations ?? []).first(where: {
                $0.identifier == operation.id
            }) {
                guard containmentOperation(existing, matches: operation) else {
                    throw EndpointLogStreamError.persistence
                }
                return
            }

            var counts = [UInt64](repeating: 0, count: 3)
            for record in operation.records {
                let index = containmentSeverityIndex(record.level)
                let next = counts[index].addingReportingOverflow(1)
                guard !next.overflow else { throw EndpointLogStreamError.persistence }
                counts[index] = next.partialValue
            }
            for loss in operation.losses {
                guard loss.count > 0 else { continue }
                let index = containmentSeverityIndex(loss.source.level)
                let next = counts[index].addingReportingOverflow(loss.count)
                guard !next.overflow else { throw EndpointLogStreamError.persistence }
                counts[index] = next.partialValue
            }
            let total = counts.reduce(UInt64(0)) { partial, count in
                let next = partial.addingReportingOverflow(count)
                return next.overflow ? UInt64.max : next.partialValue
            }
            guard total > 0, total != UInt64.max else {
                throw EndpointLogStreamError.persistence
            }
            let nextSequence = state.nextSequence.addingReportingOverflow(total)
            guard !nextSequence.overflow else { throw EndpointLogStreamError.persistence }

            let requiredEntries = counts.filter { $0 > 0 }.count
            while state.losses.count + requiredEntries > EndpointLogStreamLimitsV1.lossLedgerEntries {
                guard mergeTwoMutableLosses(&state) else {
                    throw EndpointLogStreamError.persistence
                }
            }

            var sequence = state.nextSequence
            for (index, count) in counts.enumerated() where count > 0 {
                let last = sequence + count - 1
                state.losses.append(.init(
                    identifier: UUID(),
                    interval: .init(
                        firstSequence: String(sequence),
                        lastSequence: String(last),
                        severity: containmentSeverity(index),
                        reason: .bufferPressure
                    ),
                    containmentOperationID: operation.id
                ))
                sequence = last + 1
            }
            state.nextSequence = nextSequence.partialValue
            var operations = state.containmentOperations ?? []
            operations.append(.init(
                identifier: operation.id,
                representation: .loss,
                firstSequence: state.nextSequence - total,
                recordCount: total,
                bufferedRecordCount: UInt64(operation.records.count),
                payloadSha256: try containmentOperationDigest(operation),
                firstObservedAtUnixNanoseconds: operation.firstObservedAtUnixNanoseconds,
                lastObservedAtUnixNanoseconds: operation.lastObservedAtUnixNanoseconds
            ))
            state.containmentOperations = operations
            state.health = .backpressure
        }
    }

    private func commitContainmentRecords(
        _ operation: ContainmentEndpointLogOperation,
        atUnixNanoseconds time: UInt64,
        now: UInt64
    ) throws {
        try mutate { state in
            guard var operations = state.containmentOperations,
                  let operationIndex = operations.firstIndex(where: { $0.identifier == operation.id })
            else { return }
            guard containmentOperation(operations[operationIndex], matches: operation) else {
                throw EndpointLogStreamError.persistence
            }
            guard operations[operationIndex].representation == .loss else { return }
            let operationLosses = state.losses.filter {
                $0.containmentOperationID == operation.id
            }
            let frozen = transportFrozenLossIdentifiers(state)
            guard operationLosses.allSatisfy({ !frozen.contains($0.identifier) }) else {
                return
            }

            let firstSequence = operations[operationIndex].firstSequence
            state.losses.removeAll { $0.containmentOperationID == operation.id }
            for (offset, source) in operation.records.enumerated() {
                let sequence = firstSequence + UInt64(offset)
                guard let wire = EndpointLogWireRecord(source) else {
                    appendLoss(
                        firstSequence: sequence,
                        lastSequence: sequence,
                        severity: severity(source.level),
                        reason: .recordInvalid,
                        to: &state
                    )
                    continue
                }
                let item = StoredRecord(
                    sequence: sequence,
                    severity: severity(source.level),
                    record: EndpointLogRecordV1(
                        timeUnixNano: String(time),
                        severityNumber: severityNumber(source.level),
                        severityText: severityText(source.level),
                        attributes: attributes(wire)
                    ),
                    acceptedAt: now
                )
                if try encoded(item).count > EndpointLogStreamLimitsV1.batchBytes {
                    appendLoss(for: item, reason: .recordOversize, to: &state)
                } else {
                    let insertion = state.records.firstIndex {
                        $0.sequence >= item.sequence
                    } ?? state.records.endIndex
                    state.records.insert(item, at: insertion)
                }
            }

            var overflowSequence = firstSequence + UInt64(operation.records.count)
            for loss in operation.losses where loss.count > 0 {
                let last = overflowSequence + loss.count - 1
                appendLoss(
                    firstSequence: overflowSequence,
                    lastSequence: last,
                    severity: severity(loss.source.level),
                    reason: .bufferPressure,
                    to: &state
                )
                overflowSequence = last + 1
            }
            if evictUntilWithinLimits(&state) { state.health = .backpressure }
            operations[operationIndex].representation = .records
            while operations.filter({ $0.representation == .records }).count > 16,
                  let removable = operations.firstIndex(where: { $0.representation == .records })
            {
                operations.remove(at: removable)
            }
            state.containmentOperations = operations
            compactLossLedger(&state)
        }
    }

    private func storedContainmentOperation(
        _ identifier: UUID
    ) throws -> StoredContainmentOperation? {
        try inspect { state in
            (state.containmentOperations ?? []).first(where: { $0.identifier == identifier })
        }
    }

    private func containmentOperation(
        _ stored: StoredContainmentOperation,
        matches operation: ContainmentEndpointLogOperation
    ) -> Bool {
        let marker = operation.discardMarker
        guard let storedDigest = stored.payloadSha256,
              let operationDigest = try? containmentOperationDigest(operation)
        else { return false }
        return storedDigest == operationDigest
            && stored.recordCount == marker.recordCount
            && stored.bufferedRecordCount == UInt64(operation.records.count)
            && stored.firstObservedAtUnixNanoseconds
                == marker.firstObservedAtUnixNanoseconds
            && stored.lastObservedAtUnixNanoseconds
                == marker.lastObservedAtUnixNanoseconds
    }

    private func containmentOperationDigest(
        _ operation: ContainmentEndpointLogOperation
    ) throws -> String {
        let payload = ContainmentOperationPayload(
            records: operation.records.map { source in
                .init(severity: severity(source.level), attributes: identityAttributes(source))
            },
            losses: operation.losses.map { loss in
                .init(severity: severity(loss.source.level), count: loss.count)
            }
        )
        return base64URL(Data(SHA256.hash(data: try endpointLogCanonicalJSONV1(payload))))
    }

    /// Returns a persisted gzip body byte-for-byte unchanged on every retry.
    package func pendingBatch(now: UInt64) async throws -> EndpointLogPendingBatch? {
        let preparation = try mutate { state -> BatchPreparation? in
            guard active(state.configuration, now: now) else { return nil }
            if let signing = state.signing {
                // A failed publication can leave the reservation on disk. A clock
                // correction must not extend its hold beyond the retry window.
                let distance = now >= signing.createdAt ? now - signing.createdAt : signing.createdAt - now
                if distance >= UInt64(EndpointLogStreamLimitsV1.retryMaximumDelaySeconds) {
                    state.signing = nil
                }
            }
            guard state.batch == nil, state.signing == nil else { return nil }
            expireRecords(&state, now: now)
            compactLossLedger(&state)
            guard let first = state.records.first else { return nil }
            var selected = try selectContiguousBatch(from: state.records, lossSnapshot: state.losses)
            // A full alternating loss ledger can be legal local state while
            // making the complete envelope exceed the generated node bound.
            // Merge only mutable intervals until at least one record can fit;
            // the sequence envelope widens, so coverage is retained.
            while selected.isEmpty {
                guard mergeTwoMutableLosses(&state) else { break }
                selected = try selectContiguousBatch(from: state.records, lossSnapshot: state.losses)
            }
            guard !selected.isEmpty else { return nil }
            let reservation = StoredSigning(
                firstSequence: first.sequence,
                recordSequences: selected.map(\.sequence),
                lossSnapshot: state.losses,
                createdAt: now
            )
            state.signing = reservation
            return BatchPreparation(
                firstSequence: first.sequence,
                records: selected,
                lossSnapshot: state.losses,
                reservation: reservation
            )
        }

        if let existing = try readBatch() { return pending(existing) }
        guard let preparation else { return nil }

        let signed: SignedBatch
        do {
            signed = try await sign(preparation)
        } catch EndpointLogStreamError.batchStructureExceeded {
            try mutate { state in
                guard state.batch == nil,
                      state.signing == preparation.reservation,
                      state.records.starts(with: preparation.records)
                else { return }
                state.signing = nil
                if active(state.configuration, now: now) {
                    state.health = .backpressure
                }
            }
            return try readBatch().map(pending)
        } catch {
            try mutate { state in
                guard state.batch == nil,
                      state.signing == preparation.reservation,
                      state.records.starts(with: preparation.records)
                else { return }
                state.signing = nil
                if active(state.configuration, now: now) {
                    state.health = .signingUnavailable
                }
            }
            return try readBatch().map(pending)
        }

        return try mutate { state in
            guard active(state.configuration, now: now) else {
                if state.signing == preparation.reservation {
                    state.signing = nil
                }
                return nil
            }
            if let existing = state.batch { return pending(existing) }
            guard state.signing == preparation.reservation,
                  state.records.starts(with: preparation.records)
            else { return nil }
            guard signed.requestBytes.count <= EndpointLogStreamLimitsV1.outerIngressBytes else {
                state.signing = nil
                state.health = .backpressure
                return nil
            }
            let batch = StoredBatch(
                batchID: signed.batchID,
                firstSequence: preparation.firstSequence,
                lastSequence: preparation.records.last!.sequence,
                recordSequences: preparation.records.map(\.sequence),
                lossSnapshot: preparation.lossSnapshot,
                requestBytes: signed.requestBytes,
                createdAt: now
            )
            state.signing = nil
            state.batch = batch
            return pending(batch)
        }
    }

    /// Applies the receipt/result classification supplied by the root-owned
    /// transport. Invalid receipt metadata is terminal and never retires a
    /// different batch.
    package func apply(outcome: EndpointLogBatchOutcome) throws {
        try mutate { state in
            switch outcome {
            case .accepted(let batchID, let first, let last),
                 .replayed(let batchID, let first, let last):
                let receipt = AcknowledgedBatch(
                    batchID: batchID,
                    firstSequence: first,
                    lastSequence: last
                )
                if state.lastAcknowledgedBatch == receipt { return }
                guard let batch = state.batch else {
                    refuseCurrentBatch(&state)
                    return
                }
                guard batch.batchID == batchID,
                      batch.firstSequence == first,
                      batch.lastSequence == last
                else {
                    refuseCurrentBatch(&state)
                    return
                }
                state.records.removeAll { batch.recordSequences.contains($0.sequence) }
                let acknowledgedLosses = Set(batch.lossSnapshot.map(\.identifier))
                state.losses.removeAll { acknowledgedLosses.contains($0.identifier) }
                state.lastAcknowledgedSequence = last
                state.lastAcknowledgedBatch = receipt
                state.batch = nil
                state.health = .healthy
            case .authenticationUnavailable:
                state.health = .authenticationUnavailable
            case .transportRetrying:
                state.health = .transportRetrying
            case .terminalRefusal:
                refuseCurrentBatch(&state)
            }
            compactLossLedger(&state)
        }
    }

    package func retainedRecordCount() throws -> Int { try inspect { $0.records.count } }
    package func losses() throws -> [EndpointLogLossIntervalV1] { try inspect { $0.losses.map(\.interval) } }
    package func deliveryHealth() throws -> EndpointLogStreamDeliveryHealth {
        try inspect { .init(state: $0.health, lastAcknowledgedSequence: $0.lastAcknowledgedSequence) }
    }

    /// Re-checks endpoint-authoritative consent and immutable batch identity
    /// under the cross-process lock immediately before each HTTP attempt.
    package func authorizes(_ candidate: EndpointLogPendingBatch, now: UInt64) throws -> Bool {
        try mutate { state in
            guard active(state.configuration, now: now) else {
                discardDiagnosticPayloads(from: &state, reason: .authorizationExpired)
                return false
            }
            guard let batch = state.batch else { return false }
            return pending(batch) == candidate
        }
    }

    private struct BatchPreparation: Sendable {
        let firstSequence: UInt64
        let records: [StoredRecord]
        let lossSnapshot: [StoredLoss]
        let reservation: StoredSigning
    }

    private struct SignedBatch: Sendable {
        let batchID: String
        let requestBytes: Data
    }

    /// Decide under the same lock as admission. Returning normally from the
    /// mutation would persist unchanged state and send a write failure back
    /// to the daemon for retry, possibly after streaming has been enabled.
    private func recordIfActive(now: UInt64, _ record: (inout State) throws -> Void) throws {
        struct Inactive: Error {}
        do {
            try mutate { state in
                guard active(state.configuration, now: now) else { throw Inactive() }
                try record(&state)
            }
        } catch is Inactive {
            return
        }
    }

    private func mutate<T>(_ body: (inout State) throws -> T) throws -> T {
        try Self.withLockedState(
            location: location,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID,
            fileOperations: fileOperations
        ) { lockedState in
            var mutable = lockedState.value
            let result = try body(&mutable)
            try Self.persist(mutable, location: location, directoryDescriptor: lockedState.directoryDescriptor,
                             expectedOwnerID: expectedOwnerID, expectedGroupID: expectedGroupID,
                             fileOperations: fileOperations)
            return result
        }
    }

    private func inspect<T>(_ body: (State) throws -> T) throws -> T {
        try Self.withLockedState(
            location: location,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID,
            fileOperations: fileOperations
        ) { state in try body(state.value) }
    }

    private func readBatch() throws -> StoredBatch? { try inspect(\.batch) }

    private func sign(_ preparation: BatchPreparation) async throws -> SignedBatch {
        let resourceLogs = resourceLogs(for: preparation.records)
        // These two digests cross the language boundary. They must not depend
        // on Swift declaration order: the server canonicalizes decoded maps
        // with lexicographically sorted UTF-8 keys.
        let payload = try endpointLogCanonicalJSONV1(resourceLogs)
        let lossIntervals = preparation.lossSnapshot.map(\.interval)
        let lossBytes = try endpointLogCanonicalJSONV1(lossIntervals)
        let batchID = UUID().uuidString.lowercased()
        let last = preparation.records.last!.sequence
        let signed = try endpointLogBatchSignedBytesV1(
            schemaID: EndpointLogStreamV1Constants.batchSchemaId,
            batchID: batchID,
            first: preparation.firstSequence,
            last: last,
            count: UInt64(preparation.records.count),
            lossDigest: Data(SHA256.hash(data: lossBytes)),
            payloadDigest: Data(SHA256.hash(data: payload))
        )
        let signature: Data
        do {
            guard let signingKey else { throw EndpointLogStreamError.signingUnavailable }
            signature = try await signingKey.sign(signed, purpose: .endpointLogBatchV1)
        } catch {
            throw EndpointLogStreamError.signingUnavailable
        }
        guard signature.count == EndpointLogStreamLimitsV1.p1363SignatureBytes else {
            throw EndpointLogStreamError.signingUnavailable
        }
        let normalizedSignature: String
        do {
            normalizedSignature = try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
                base64URL(signature)
            )
        } catch {
            throw EndpointLogStreamError.signingUnavailable
        }
        let envelope = EndpointLogBatchEnvelopeV1(
            batchId: batchID,
            firstSequence: String(preparation.firstSequence),
            lastSequence: String(last),
            recordCount: String(preparation.records.count),
            resourceLogs: resourceLogs,
            lossIntervals: lossIntervals,
            lossLedgerSha256: base64URL(Data(SHA256.hash(data: lossBytes))),
            uncompressedPayloadSha256: base64URL(Data(SHA256.hash(data: payload))),
            signature: EndpointLogBatchSignatureV1(value: normalizedSignature)
        )
        let encodedEnvelope = try encoded(envelope)
        guard endpointLogJSONStructureWithinGeneratedLimits(encodedEnvelope) else {
            throw EndpointLogStreamError.batchStructureExceeded
        }
        return SignedBatch(batchID: batchID, requestBytes: try fileOperations.gzip(encodedEnvelope))
    }

    private func selectContiguousBatch(
        from records: [StoredRecord],
        lossSnapshot: [StoredLoss]
    ) throws -> [StoredRecord] {
        let baseline = structureEnvelope(records: [], lossSnapshot: lossSnapshot)
        let baselineData = try encoded(baseline)
        guard var aggregateNodes = endpointLogJSONNodeCount(baselineData),
              aggregateNodes <= EndpointLogStreamLimitsV1.aggregateJsonNodes
        else { return [] }

        var selected: [StoredRecord] = []
        var payloadBytes = 2 // The empty JSON array.
        var envelopeBytes = baselineData.count
        var envelopeMetadataBytes = 3 // firstSequence, lastSequence and recordCount are "0".
        for record in records.prefix(EndpointLogStreamLimitsV1.batchRecords) {
            if let previous = selected.last, record.sequence != previous.sequence + 1 { break }
            let recordData = try encoded(record.record)
            guard let recordNodes = endpointLogJSONNodeCount(recordData) else { break }
            let separatorBytes = selected.isEmpty ? 0 : 1
            let nextCount = selected.count + 1
            let nextEnvelopeMetadataBytes = String(
                selected.first?.sequence ?? record.sequence
            ).utf8.count + String(record.sequence).utf8.count + String(nextCount).utf8.count
            let nextPayloadBytes = payloadBytes.addingReportingOverflow(
                separatorBytes + recordData.count
            )
            let nextEnvelopeBytes = envelopeBytes.addingReportingOverflow(
                separatorBytes + recordData.count
                    + nextEnvelopeMetadataBytes - envelopeMetadataBytes
            )
            let nextAggregateNodes = aggregateNodes.addingReportingOverflow(recordNodes)
            guard !nextPayloadBytes.overflow,
                  !nextEnvelopeBytes.overflow,
                  !nextAggregateNodes.overflow,
                  nextPayloadBytes.partialValue <= EndpointLogStreamLimitsV1.batchBytes,
                  nextEnvelopeBytes.partialValue <= EndpointLogStreamLimitsV1.outerIngressBytes,
                  nextAggregateNodes.partialValue <= EndpointLogStreamLimitsV1.aggregateJsonNodes
            else { break }
            selected.append(record)
            payloadBytes = nextPayloadBytes.partialValue
            envelopeBytes = nextEnvelopeBytes.partialValue
            envelopeMetadataBytes = nextEnvelopeMetadataBytes
            aggregateNodes = nextAggregateNodes.partialValue
        }
        guard !selected.isEmpty,
              try fitsBatchStructure(selected, lossSnapshot: lossSnapshot)
        else { return [] }
        return selected
    }

    private func fitsBatchStructure(
        _ records: [StoredRecord],
        lossSnapshot: [StoredLoss]
    ) throws -> Bool {
        guard !records.isEmpty else { return false }
        return endpointLogJSONStructureWithinGeneratedLimits(
            try encoded(structureEnvelope(records: records, lossSnapshot: lossSnapshot))
        )
    }

    private func structureEnvelope(
        records: [StoredRecord],
        lossSnapshot: [StoredLoss]
    ) -> EndpointLogBatchEnvelopeV1 {
        let firstSequence = records.first?.sequence ?? 0
        let lastSequence = records.last?.sequence ?? firstSequence
        return EndpointLogBatchEnvelopeV1(
            batchId: UUID().uuidString.lowercased(),
            firstSequence: String(firstSequence),
            lastSequence: String(lastSequence),
            recordCount: String(records.count),
            resourceLogs: resourceLogs(for: records),
            lossIntervals: lossSnapshot.map(\.interval),
            lossLedgerSha256: base64URL(Data(repeating: 0, count: EndpointLogStreamLimitsV1.digestBytes)),
            uncompressedPayloadSha256: base64URL(Data(repeating: 0, count: EndpointLogStreamLimitsV1.digestBytes)),
            signature: .init(value: base64URL(Data(repeating: 0, count: EndpointLogStreamLimitsV1.p1363SignatureBytes)))
        )
    }

    private func resourceLogs(for records: [StoredRecord]) -> [EndpointLogResourceLogsV1] {
        [EndpointLogResourceLogsV1(
            resource: EndpointLogResourceV1(attributes: [
                attribute("service.name", "brewmdm.endpoint"),
                attribute("service.namespace", BrewMDMAgentBuild.variant.productIdentifierPrefix),
                attribute("telemetry.sdk.name", "brewmdm"),
                attribute("telemetry.sdk.language", "swift"),
            ]),
            scopeLogs: [EndpointLogScopeLogsV1(logRecords: records.map(\.record))]
        )]
    }

    private func expireRecords(_ state: inout State, now: UInt64) {
        // A clock correction can put older acceptance times later in sequence order.
        let maximumAge = UInt64(EndpointLogStreamLimitsV1.batchMaximumAgeSeconds)
        let expired = state.records.filter { now >= $0.acceptedAt && now - $0.acceptedAt >= maximumAge }
        if !expired.isEmpty {
            discard(records: expired, reason: .batchExpired, from: &state)
        }
    }

    private func discardDiagnosticPayloads(
        from state: inout State,
        reason: EndpointLogLossReasonV1
    ) {
        guard state.configuration?.retentionClass == .diagnostic else { return }
        discard(records: state.records, reason: reason, from: &state)
        state.signing = nil
        state.batch = nil
        compactLossLedger(&state)
    }

    private func discard(
        records: [StoredRecord],
        reason: EndpointLogLossReasonV1,
        from state: inout State
    ) {
        let sequences = Set(records.map(\.sequence))
        state.records.removeAll { sequences.contains($0.sequence) }
        for record in records { appendLoss(for: record, reason: reason, to: &state) }
    }

    private func refuseCurrentBatch(_ state: inout State) {
        guard let batch = state.batch else {
            state.health = .terminalRefusal
            return
        }
        let records = state.records.filter { batch.recordSequences.contains($0.sequence) }
        discard(records: records, reason: .serverRefused, from: &state)
        state.batch = nil
        state.health = .terminalRefusal
        compactLossLedger(&state)
    }

    @discardableResult
    private func evictUntilWithinLimits(_ state: inout State) -> Bool {
        var evicted = false
        while state.records.count > EndpointLogStreamLimitsV1.outboxRecords || retainedBytes(state) > EndpointLogStreamLimitsV1.outboxBytes {
            guard let index = evictionIndex(state) else { break }
            let record = state.records.remove(at: index)
            appendLoss(for: record, reason: .bufferPressure, to: &state)
            evicted = true
        }
        return evicted
    }

    private func retainedBytes(_ state: State) -> Int {
        state.records.reduce(0) { $0 + ((try? encoded($1))?.count ?? EndpointLogStreamLimitsV1.outboxBytes) }
    }

    private func evictionIndex(_ state: State) -> Int? {
        let frozenSequences = Set((state.batch?.recordSequences ?? []) + (state.signing?.recordSequences ?? []))
        for severity in [EndpointLogSeverityV1.debug, .info, .error] {
            if let index = state.records.firstIndex(where: {
                $0.severity == severity && !frozenSequences.contains($0.sequence)
            }) { return index }
        }
        return nil
    }

    private func appendLoss(
        for record: StoredRecord,
        reason: EndpointLogLossReasonV1,
        to state: inout State
    ) {
        appendLoss(
            firstSequence: record.sequence,
            lastSequence: record.sequence,
            severity: record.severity,
            reason: reason,
            to: &state
        )
    }

    private func appendLoss(
        firstSequence: UInt64,
        lastSequence: UInt64,
        severity: EndpointLogSeverityV1,
        reason: EndpointLogLossReasonV1,
        to state: inout State
    ) {
        let interval = EndpointLogLossIntervalV1(
            firstSequence: String(firstSequence),
            lastSequence: String(lastSequence),
            severity: severity,
            reason: reason
        )
        let frozenIdentifiers = frozenLossIdentifiers(state)
        if let index = state.losses.indices.last(where: {
            !frozenIdentifiers.contains(state.losses[$0].identifier)
        }),
           state.losses[index].interval.severity == interval.severity,
           state.losses[index].interval.reason == interval.reason,
           firstSequence > 0,
           UInt64(state.losses[index].interval.lastSequence) == firstSequence - 1 {
            state.losses[index].interval.lastSequence = interval.lastSequence
        } else {
            state.losses.append(.init(identifier: UUID(), interval: interval))
        }
        compactLossLedger(&state)
    }

    /// Compacts only mutable loss entries. A signing reservation or in-flight
    /// batch owns immutable loss snapshots, so new loss accounting is deferred
    /// when the frozen entries consume the entire ledger.
    private func compactLossLedger(_ state: inout State) {
        if state.batch == nil, state.signing == nil,
           let deferred = state.deferredLosses, !deferred.isEmpty {
            state.losses.append(contentsOf: deferred)
            state.deferredLosses = nil
        }

        let frozenIdentifiers = frozenLossIdentifiers(state)
        while state.losses.count > EndpointLogStreamLimitsV1.lossLedgerEntries {
            if !mergeTwoMutableLosses(&state, frozenIdentifiers: frozenIdentifiers) {
                guard let index = state.losses.firstIndex(where: {
                    !frozenIdentifiers.contains($0.identifier)
                }) else { break }
                var deferred = state.deferredLosses ?? []
                deferred.append(state.losses.remove(at: index))
                state.deferredLosses = deferred
            }
        }

        if let deferred = state.deferredLosses, deferred.count > EndpointLogStreamLimitsV1.lossLedgerEntries {
            var compacted = deferred
            while compacted.count > EndpointLogStreamLimitsV1.lossLedgerEntries,
                  let first = compacted.first,
                  let second = compacted.dropFirst().first {
                let merged = mergedLoss(first, second)
                compacted.removeFirst(2)
                compacted.insert(merged, at: 0)
            }
            state.deferredLosses = compacted
        }

        let liveContainmentOperations = Set(
            state.losses.compactMap(\.containmentOperationID)
                + (state.deferredLosses ?? []).compactMap(\.containmentOperationID)
                + (state.batch?.lossSnapshot ?? []).compactMap(\.containmentOperationID)
                + (state.signing?.lossSnapshot ?? []).compactMap(\.containmentOperationID)
        )
        state.containmentOperations?.removeAll { operation in
            operation.representation == .loss
                && !liveContainmentOperations.contains(operation.identifier)
        }
    }

    @discardableResult
    private func mergeTwoMutableLosses(
        _ state: inout State,
        frozenIdentifiers: Set<UUID>? = nil
    ) -> Bool {
        let frozen = frozenIdentifiers
            ?? frozenLossIdentifiers(state)
        let mutableIndices = state.losses.indices.filter {
            !frozen.contains(state.losses[$0].identifier)
        }
        guard mutableIndices.count >= 2 else { return false }
        let firstIndex = mutableIndices[0]
        let secondIndex = mutableIndices[1]
        let merged = mergedLoss(state.losses[firstIndex], state.losses[secondIndex])
        state.losses.remove(at: secondIndex)
        state.losses[firstIndex] = merged
        return true
    }

    private func mergedLoss(_ first: StoredLoss, _ second: StoredLoss) -> StoredLoss {
        let firstSequence = min(
            UInt64(first.interval.firstSequence)!,
            UInt64(second.interval.firstSequence)!
        )
        let lastSequence = max(
            UInt64(first.interval.lastSequence)!,
            UInt64(second.interval.lastSequence)!
        )
        return .init(
            identifier: UUID(),
            interval: .init(
                firstSequence: String(firstSequence),
                lastSequence: String(lastSequence),
                severity: first.interval.severity,
                reason: first.interval.reason
            )
        )
    }

    private func frozenLossIdentifiers(_ state: State) -> Set<UUID> {
        transportFrozenLossIdentifiers(state)
            .union(state.losses.compactMap { loss in
                loss.containmentOperationID == nil ? nil : loss.identifier
            })
    }

    private func transportFrozenLossIdentifiers(_ state: State) -> Set<UUID> {
        Set((state.batch?.lossSnapshot ?? []).map(\.identifier))
            .union((state.signing?.lossSnapshot ?? []).map(\.identifier))
    }

    private func pending(_ batch: StoredBatch) -> EndpointLogPendingBatch {
        .init(
            requestBytes: batch.requestBytes,
            batchID: batch.batchID,
            firstSequence: batch.firstSequence,
            lastSequence: batch.lastSequence,
            recordCount: UInt64(batch.recordSequences.count),
            lossIntervals: batch.lossSnapshot.map(\.interval)
        )
    }

    private func active(_ configuration: EndpointLogStreamConfigurationV1?, now: UInt64) -> Bool {
        configuration?.state == .enabled && configuration!.expiresAt > now
    }

    private static func valid(_ configuration: EndpointLogStreamConfigurationV1) -> Bool {
        configuration.schemaId == EndpointLogStreamV1Constants.configurationSchemaId
            && configuration.protocolVersion == EndpointLogStreamV1Constants.protocolVersion
            && configuration.expiresAt > configuration.issuedAt
            && configuration.expiresAt - configuration.issuedAt
                <= UInt64(EndpointLogStreamLimitsV1.configurationMaximumLifetimeSeconds)
    }

    private static func withLockedState<T>(
        location: URL,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        fileOperations: EndpointLogStreamFileOperations,
        _ body: (LockedState) throws -> T
    ) throws -> T {
        let directory = location.deletingLastPathComponent().path
        // Descriptor-relative names and `O_RESOLVE_BENEATH` provide the
        // required boundary for every final component.
        let directoryDescriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryDescriptor >= 0 else { throw EndpointLogStreamError.persistence }
        defer { _ = close(directoryDescriptor) }
        var directoryStatus = stat()
        guard fstat(directoryDescriptor, &directoryStatus) == 0,
              (directoryStatus.st_mode & S_IFMT) == S_IFDIR,
              directoryStatus.st_uid == expectedOwnerID,
              directoryStatus.st_gid == expectedGroupID,
              (directoryStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else { throw EndpointLogStreamError.persistence }

        let lockName = ".\(location.lastPathComponent).lock"
        var createdLock = false
        var lockDescriptor = openat(
            directoryDescriptor, lockName,
            O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        if lockDescriptor >= 0 {
            createdLock = true
        } else if errno == EEXIST {
            lockDescriptor = openat(
                directoryDescriptor, lockName,
                O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
        }
        guard lockDescriptor >= 0 else { throw EndpointLogStreamError.persistence }
        defer { _ = close(lockDescriptor) }
        guard (!createdLock || (fchown(lockDescriptor, expectedOwnerID, expectedGroupID) == 0
            && fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0)),
              try isSafeFile(
                lockDescriptor,
                expectedOwnerID: expectedOwnerID,
                expectedGroupID: expectedGroupID,
                maximumBytes: 0,
                allowsEmpty: true,
                requiresEmpty: true
              )
        else { throw EndpointLogStreamError.persistence }
        guard fileOperations.lock(lockDescriptor) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                throw EndpointLogStreamError.lockContended
            }
            throw EndpointLogStreamError.persistence
        }
        defer { _ = flock(lockDescriptor, LOCK_UN) }

        let state = try load(
            location: location,
            directoryDescriptor: directoryDescriptor,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID
        )
        return try body(.init(value: state, directoryDescriptor: directoryDescriptor))
    }

    private struct LockedState {
        let value: State
        let directoryDescriptor: Int32
    }

    private static func load(
        location: URL,
        directoryDescriptor: Int32,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t
    ) throws -> State {
        let descriptor = openat(
            directoryDescriptor, location.lastPathComponent,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return State() }
            throw EndpointLogStreamError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(
            descriptor,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID,
            maximumBytes: maximumPersistedBytes,
            allowsEmpty: false
        )
        else { throw EndpointLogStreamError.persistence }
        let bytes = try readAll(descriptor, maximumBytes: maximumPersistedBytes)
        guard let state = try? JSONDecoder().decode(State.self, from: bytes), valid(state) else {
            throw EndpointLogStreamError.persistence
        }
        return state
    }

    private static func persist(
        _ state: State,
        location: URL,
        directoryDescriptor: Int32,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        fileOperations: EndpointLogStreamFileOperations
    ) throws {
        let bytes = try encoded(state)
        guard bytes.count <= maximumPersistedBytes else {
            throw EndpointLogStreamError.persistence
        }
        let temporaryName = ".\(location.lastPathComponent).tmp"
        try removeSafeTemporary(
            directoryDescriptor: directoryDescriptor,
            temporaryName: temporaryName,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID,
            fsyncCall: fileOperations.fsync
        )
        let descriptor = openat(
            directoryDescriptor, temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw EndpointLogStreamError.persistence }
        var published = false
        defer {
            _ = close(descriptor)
            if !published { _ = unlinkat(directoryDescriptor, temporaryName, 0) }
        }
        guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
              try isSafeFile(
                descriptor,
                expectedOwnerID: expectedOwnerID,
                expectedGroupID: expectedGroupID,
                maximumBytes: maximumPersistedBytes,
                allowsEmpty: true
              )
        else { throw EndpointLogStreamError.persistence }
        try fileOperations.write(bytes, descriptor)
        guard fileOperations.fsync(descriptor) == 0 else { throw EndpointLogStreamError.persistence }
        guard fileOperations.rename(
            directoryDescriptor,
            temporaryName,
            directoryDescriptor,
            location.lastPathComponent
        ) == 0
        else { throw EndpointLogStreamError.persistence }
        published = true
        guard fileOperations.fsync(directoryDescriptor) == 0 else { throw EndpointLogStreamError.persistence }
    }

    private static func removeSafeTemporary(
        directoryDescriptor: Int32,
        temporaryName: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        fsyncCall: @Sendable (Int32) -> Int32
    ) throws {
        let descriptor = openat(
            directoryDescriptor,
            temporaryName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw EndpointLogStreamError.persistence
        }
        defer { _ = close(descriptor) }
        guard try isSafeFile(
            descriptor,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: expectedGroupID,
            maximumBytes: maximumPersistedBytes,
            allowsEmpty: true
        ), unlinkat(directoryDescriptor, temporaryName, 0) == 0,
        fsyncCall(directoryDescriptor) == 0
        else { throw EndpointLogStreamError.persistence }
    }

    private static func isSafeFile(
        _ descriptor: Int32,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        maximumBytes: Int,
        allowsEmpty: Bool,
        requiresEmpty: Bool = false
    ) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw EndpointLogStreamError.persistence
        }
        let safe = (status.st_mode & S_IFMT) == S_IFREG
            && status.st_nlink == 1
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == (S_IRUSR | S_IWUSR)
            && status.st_size <= off_t(maximumBytes)
            && (allowsEmpty || status.st_size > 0)
            && (!requiresEmpty || status.st_size == 0)
        return safe
    }

    private static func valid(_ state: State) -> Bool {
        state.nextSequence > 0
            && (state.configuration.map(Self.valid) ?? true)
            && state.records.allSatisfy { $0.sequence > 0 && $0.sequence < state.nextSequence }
            && state.records == state.records.sorted { $0.sequence < $1.sequence }
            && Set(state.records.map(\.sequence)).count == state.records.count
            && state.losses.count <= EndpointLogStreamLimitsV1.lossLedgerEntries
            && (state.deferredLosses?.count ?? 0) <= EndpointLogStreamLimitsV1.lossLedgerEntries
            && state.losses.allSatisfy { loss in
                guard let first = UInt64(loss.interval.firstSequence),
                      let last = UInt64(loss.interval.lastSequence)
                else { return false }
                return first > 0 && first <= last
            }
            && (state.deferredLosses ?? []).allSatisfy { loss in
                guard let first = UInt64(loss.interval.firstSequence),
                      let last = UInt64(loss.interval.lastSequence)
                else { return false }
                return first > 0 && first <= last
            }
            && (state.containmentOperations?.count ?? 0)
                <= EndpointLogStreamLimitsV1.lossLedgerEntries + 16
            && Set((state.containmentOperations ?? []).map(\.identifier)).count
                == (state.containmentOperations?.count ?? 0)
            && (state.containmentOperations ?? []).allSatisfy { operation in
                operation.firstSequence > 0
                    && operation.firstSequence < state.nextSequence
                    && operation.recordCount > 0
                    && operation.bufferedRecordCount <= operation.recordCount
                    && operation.firstObservedAtUnixNanoseconds
                        <= operation.lastObservedAtUnixNanoseconds
            }
            && state.signing.map { signing in
                guard state.batch == nil,
                      signing.firstSequence > 0,
                      !signing.recordSequences.isEmpty,
                      let count = UInt64(exactly: signing.recordSequences.count)
                else { return false }
                let last = signing.firstSequence.addingReportingOverflow(count - 1)
                guard !last.overflow,
                      signing.recordSequences.first == signing.firstSequence,
                      signing.recordSequences == Array(signing.firstSequence...last.partialValue)
                else { return false }
                return signing.recordSequences.allSatisfy { sequence in
                    state.records.contains { $0.sequence == sequence }
                }
            } ?? true
            && state.batch.map { batch in
                guard batch.firstSequence > 0,
                      batch.firstSequence <= batch.lastSequence,
                      let expectedCount = Int(exactly: batch.lastSequence - batch.firstSequence + 1)
                else { return false }
                return UUID(uuidString: batch.batchID) != nil
                    && expectedCount <= EndpointLogStreamLimitsV1.batchRecords
                    && batch.recordSequences.count == expectedCount
                    && batch.recordSequences == Array(batch.firstSequence...batch.lastSequence)
                    && batch.recordSequences.allSatisfy { sequence in state.records.contains { $0.sequence == sequence } }
                    && batch.lossSnapshot.count <= EndpointLogStreamLimitsV1.lossLedgerEntries
                    && batch.requestBytes.starts(with: Data([0x1F, 0x8B]))
                    && batch.requestBytes.count <= EndpointLogStreamLimitsV1.outerIngressBytes
            } ?? true
            && state.lastAcknowledgedBatch.map { receipt in
                UUID(uuidString: receipt.batchID) != nil
                    && receipt.firstSequence > 0
                    && receipt.firstSequence <= receipt.lastSequence
            } ?? true
    }

    private static func readAll(_ descriptor: Int32, maximumBytes: Int) throws -> Data {
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: maximumBytes)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw EndpointLogStreamError.persistence }
            if count == 0 { return bytes }
            guard bytes.count <= maximumBytes - count else { throw EndpointLogStreamError.persistence }
            bytes.append(buffer, count: count)
        }
    }

}

private let maximumPersistedBytes = EndpointLogStreamLimitsV1.outboxBytes
    + EndpointLogStreamLimitsV1.outerIngressBytes

private func writeEndpointLogData(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { raw in
        guard let baseAddress = raw.baseAddress else { throw EndpointLogStreamError.persistence }
        var offset = 0
        while offset < raw.count {
            let count = Darwin.write(descriptor, baseAddress.advanced(by: offset), raw.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw EndpointLogStreamError.persistence }
            offset += count
        }
    }
}

private extension EndpointLogStreamOutbox {
    func containmentSeverityIndex(_ level: BrewMDMEndpointLogLevel) -> Int {
        switch level { case .debug: 0; case .info: 1; case .error: 2 }
    }

    func containmentSeverity(_ index: Int) -> EndpointLogSeverityV1 {
        switch index { case 0: .debug; case 1: .info; default: .error }
    }

    /// The attributes the device origin receives, in the schema's order.
    func attributes(_ record: EndpointLogWireRecord) -> [EndpointLogAttributeV1] {
        var result = [attribute("brewmdm.component", record.component.rawValue), attribute("brewmdm.event", record.event.rawValue)]
        if let stage = record.stage { result.append(attribute("brewmdm.stage", stage.rawValue)) }
        if let cause = record.cause { result.append(attribute("brewmdm.cause", cause)) }
        if let disposition = record.disposition { result.append(attribute("brewmdm.disposition", disposition.rawValue)) }
        if let kind = record.localCommandKind {
            result.append(attribute(EndpointLogLocalCommandKindV1.attributeKey, kind.rawValue))
        }
        return result
    }

    /// Identifies a containment operation's content for replay matching only;
    /// it never reaches the request body.
    func identityAttributes(_ record: BrewMDMEndpointLogRecord) -> [EndpointLogAttributeV1] {
        var result = [attribute("brewmdm.component", record.component.rawValue), attribute("brewmdm.event", record.event.rawValue)]
        if let stage = record.stage { result.append(attribute("brewmdm.stage", stage.rawValue)) }
        if let cause = record.cause { result.append(attribute("brewmdm.cause", cause.value)) }
        if let disposition = record.disposition { result.append(attribute("brewmdm.disposition", disposition.rawValue)) }
        if let kind = EndpointLogWireRecord.qualifiedLocalCommand(in: record) {
            result.append(attribute(EndpointLogLocalCommandKindV1.attributeKey, kind.rawValue))
        }
        return result
    }

    func severity(_ level: BrewMDMEndpointLogLevel) -> EndpointLogSeverityV1 {
        switch level { case .debug: .debug; case .info: .info; case .error: .error }
    }

    func severityNumber(_ level: BrewMDMEndpointLogLevel) -> UInt64 {
        switch level { case .debug: 5; case .info: 9; case .error: 17 }
    }

    func severityText(_ level: BrewMDMEndpointLogLevel) -> String {
        switch level { case .debug: "DEBUG"; case .info: "INFO"; case .error: "ERROR" }
    }
}

private func attribute(_ key: String, _ value: String) -> EndpointLogAttributeV1 {
    .init(key: key, value: .init(stringValue: value))
}

private func encoded<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    return try encoder.encode(value)
}

/// Stable recursive key order for the two digest-bound structures. This is
/// deliberately separate from request-envelope serialization: only these
/// bytes are recomputed by the Go map canonicalizer.
package func endpointLogCanonicalJSONV1<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

private func endpointLogJSONStructureWithinGeneratedLimits(_ data: Data) -> Bool {
    guard data.count <= EndpointLogStreamLimitsV1.outerIngressBytes,
          let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    else { return false }
    var nodes = 0
    return walkEndpointLogJSONValue(value, containerDepth: 0, nodes: &nodes)
}

private func endpointLogJSONNodeCount(_ data: Data) -> Int? {
    guard let value = try? JSONSerialization.jsonObject(
        with: data,
        options: [.fragmentsAllowed]
    ) else { return nil }
    var nodes = 0
    countEndpointLogJSONNodes(value, nodes: &nodes)
    return nodes
}

private func countEndpointLogJSONNodes(_ value: Any, nodes: inout Int) {
    nodes += 1
    if let object = value as? [String: Any] {
        for child in object.values { countEndpointLogJSONNodes(child, nodes: &nodes) }
    } else if let array = value as? [Any] {
        for child in array { countEndpointLogJSONNodes(child, nodes: &nodes) }
    }
}

private func walkEndpointLogJSONValue(
    _ value: Any,
    containerDepth: Int,
    nodes: inout Int
) -> Bool {
    nodes += 1
    guard nodes <= EndpointLogStreamLimitsV1.aggregateJsonNodes else { return false }
    if let object = value as? [String: Any] {
        let depth = containerDepth + 1
        guard depth <= EndpointLogStreamLimitsV1.nestingDepth else { return false }
        for child in object.values {
            guard walkEndpointLogJSONValue(child, containerDepth: depth, nodes: &nodes) else {
                return false
            }
        }
    } else if let array = value as? [Any] {
        let depth = containerDepth + 1
        guard depth <= EndpointLogStreamLimitsV1.nestingDepth else { return false }
        for child in array {
            guard walkEndpointLogJSONValue(child, containerDepth: depth, nodes: &nodes) else {
                return false
            }
        }
    }
    return true
}

private func base64URL<C: Collection>(_ value: C) -> String where C.Element == UInt8 {
    Data(value).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func gzipEndpointLogData(_ data: Data) throws -> Data {
    var stream = z_stream()
    guard deflateInit2_(
        &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, MAX_WBITS + 16,
        MAX_MEM_LEVEL, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
    ) == Z_OK else { throw EndpointLogStreamError.persistence }
    defer { deflateEnd(&stream) }

    var output = Data()
    let result: Int32 = try data.withUnsafeBytes { input in
        guard let inputBase = input.bindMemory(to: Bytef.self).baseAddress else {
            throw EndpointLogStreamError.persistence
        }
        stream.next_in = UnsafeMutablePointer(mutating: inputBase)
        stream.avail_in = uInt(data.count)
        var status: Int32 = Z_OK
        repeat {
            var buffer = [Bytef](repeating: 0, count: EndpointLogStreamLimitsV1.outerIngressBytes)
            status = buffer.withUnsafeMutableBufferPointer { destination in
                stream.next_out = destination.baseAddress
                stream.avail_out = uInt(destination.count)
                let code = deflate(&stream, Z_FINISH)
                let written = destination.count - Int(stream.avail_out)
                output.append(destination.baseAddress!, count: written)
                return code
            }
        } while status == Z_OK
        return status
    }
    guard result == Z_STREAM_END else { throw EndpointLogStreamError.persistence }
    return output
}

package func endpointLogBatchSignedBytesV1(
    schemaID: String,
    batchID: String,
    first: UInt64,
    last: UInt64,
    count: UInt64,
    lossDigest: Data,
    payloadDigest: Data
) throws -> Data {
    guard let uuid = UUID(uuidString: batchID),
          first <= last,
          count == last - first + 1,
          lossDigest.count == EndpointLogStreamLimitsV1.digestBytes,
          payloadDigest.count == EndpointLogStreamLimitsV1.digestBytes
    else { throw EndpointLogStreamError.signingUnavailable }
    let uuidBytes = withUnsafeBytes(of: uuid.uuid) { Data($0) }
    func integer(_ value: UInt64) -> Data {
        var number = value.bigEndian
        return Data(bytes: &number, count: MemoryLayout<UInt64>.size)
    }
    var result = Data()
    for frame in [Data(schemaID.utf8), uuidBytes, integer(first), integer(last), integer(count), lossDigest, payloadDigest] {
        guard frame.count <= Int(UInt16.max) else { throw EndpointLogStreamError.signingUnavailable }
        var length = UInt16(frame.count).bigEndian
        result.append(Data(bytes: &length, count: MemoryLayout<UInt16>.size))
        result.append(frame)
    }
    return result
}
