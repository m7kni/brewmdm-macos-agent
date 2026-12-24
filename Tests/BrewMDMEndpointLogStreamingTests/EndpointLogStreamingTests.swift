import BrewMDMDeviceIdentity
import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing
import zlib

@Test("configuration is endpoint authoritative and expiry deletes diagnostic payloads")
func configurationExpiry() async throws {
    let box = try outbox()
    try await box.apply(configuration: enabled(until: 20), now: 10)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 10)
    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.status(now: 20) == .expired(at: 20))
    #expect(try await box.retainedRecordCount() == 0)
    try await box.apply(configuration: .init(state: .disabled, issuedAt: 21, expiresAt: 22, retentionClass: .diagnostic), now: 21)
    #expect(try await box.status(now: 21) == .disabled)
    #expect(try await box.pendingBatch(now: 21) == nil)
}

@Test("a clock rollback cannot hide an expired record behind a later timestamp")
func expiredLogAfterClockRollback() async throws {
    let box = try outbox()
    let deadline = 1 + UInt64(EndpointLogStreamLimitsV1.batchMaximumAgeSeconds)
    try await box.apply(configuration: enabled(until: deadline + 2), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 2, now: 2)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)

    let batch = try #require(await box.pendingBatch(now: deadline))
    #expect(batch.firstSequence == 1)
    #expect(batch.lastSequence == 1)
    #expect(batch.lossIntervals.map(\.firstSequence) == ["2"])
    #expect(batch.lossIntervals.map(\.lastSequence) == ["2"])
    #expect(batch.lossIntervals.map(\.reason) == [.batchExpired])
    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.pendingBatch(now: deadline + 1) == batch)
}

@Test("generated configuration bound and formed batches remain retryable at local age")
func generatedBoundsAndExpiry() async throws {
    let box = try outbox()
    let maximumLifetime = UInt64(EndpointLogStreamLimitsV1.configurationMaximumLifetimeSeconds)
    try await box.apply(configuration: .init(state: .enabled, issuedAt: 1, expiresAt: 1 + maximumLifetime, retentionClass: .diagnostic), now: 1)
    await #expect(throws: EndpointLogStreamError.invalidConfiguration) {
        try await box.apply(configuration: .init(state: .enabled, issuedAt: 1, expiresAt: 2 + maximumLifetime, retentionClass: .diagnostic), now: 1)
    }
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    let pending = try #require(await box.pendingBatch(now: 1))
    let aged = try #require(
        await box.pendingBatch(now: 1 + UInt64(EndpointLogStreamLimitsV1.batchMaximumAgeSeconds))
    )
    #expect(aged == pending)
    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.losses().allSatisfy { $0.reason != .batchExpired })
    #expect(try await box.deliveryHealth().state == .healthy)
}

@Test("admission is whitelist-only and the complete envelope is gzip transport bytes")
func sanitizedGzipAdmission() async throws {
    let box = try outbox()
    try await box.apply(configuration: enabled(), now: 1)
    try await box.record(record(.catalogueRequestFailed, cause: .httpStatus(503), digest: "secret-digest", packageIdentifier: "package"), atUnixNanoseconds: 7, now: 1)
    let batch = try #require(await box.pendingBatch(now: 1))
    #expect(batch.requestBytes.starts(with: Data([0x1F, 0x8B])))
    let text = try #require(String(data: try gunzip(batch.requestBytes), encoding: .utf8))
    #expect(text.contains("brewmdm.component"))
    #expect(text.contains("http-503"))
    #expect(!text.contains("secret-digest"))
    #expect(!text.contains("package"))
    #expect(!text.contains("body"))
}

@Test("digest-bound resource logs and loss intervals use sorted-key canonical JSON")
func canonicalDigestBytes() throws {
    let resourceLogs = [EndpointLogResourceLogsV1(
        resource: .init(attributes: [
            .init(key: "service.name", value: .init(stringValue: "brewmdm.endpoint")),
            .init(key: "service.namespace", value: .init(stringValue: "test-product-prefix")),
            .init(key: "telemetry.sdk.name", value: .init(stringValue: "brewmdm")),
            .init(key: "telemetry.sdk.language", value: .init(stringValue: "swift")),
        ]),
        scopeLogs: [.init(logRecords: [.init(
            timeUnixNano: "1786704000123456789", severityNumber: 9, severityText: "INFO",
            attributes: [
                .init(key: "brewmdm.component", value: .init(stringValue: "daemon")),
                .init(key: "brewmdm.event", value: .init(stringValue: "daemon-started")),
                .init(key: "brewmdm.disposition", value: .init(stringValue: "available")),
            ]
        )])]
    )]
    let losses = [EndpointLogLossIntervalV1(firstSequence: "35", lastSequence: "36", severity: .debug, reason: .bufferPressure)]
    let payload = try endpointLogCanonicalJSONV1(resourceLogs)
    let lossBytes = try endpointLogCanonicalJSONV1(losses)
    #expect(try #require(String(data: payload, encoding: .utf8)) == """
    [{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"brewmdm.endpoint"}},{"key":"service.namespace","value":{"stringValue":"test-product-prefix"}},{"key":"telemetry.sdk.name","value":{"stringValue":"brewmdm"}},{"key":"telemetry.sdk.language","value":{"stringValue":"swift"}}]},"scopeLogs":[{"logRecords":[{"attributes":[{"key":"brewmdm.component","value":{"stringValue":"daemon"}},{"key":"brewmdm.event","value":{"stringValue":"daemon-started"}},{"key":"brewmdm.disposition","value":{"stringValue":"available"}}],"severityNumber":9,"severityText":"INFO","timeUnixNano":"1786704000123456789"}],"scope":{}}]}]
    """)
    #expect(base64URL(Data(SHA256.hash(data: payload))) == "4g7pc7dZfwbE0wlA0dbieTPTMSgn0HM_YShUe8R-3LE")
    #expect(base64URL(Data(SHA256.hash(data: lossBytes))) == "tZix-dVDPcUVgWbPPkVG-neTbf6gAdkF4rfDWjW3siY")
}

@Test("outbox state survives restart and two interleaved instances do not lose sequence state")
func persistentInterleavedState() async throws {
    let directory = try temporaryDirectory()
    let location = directory.appendingPathComponent("outbox.json")
    let key = TestKey()
    let daemon = try EndpointLogStreamOutbox(location: location, signingKey: key)
    try await daemon.apply(configuration: enabled(), now: 1)
    let recorder = try EndpointLogStreamOutbox.makeRecorder(
        location: location,
        now: { 1 },
        unixNanoseconds: { 1 }
    )
    try await recorder.record(record(.containmentStarted))
    try await daemon.record(record(.policyConverged), atUnixNanoseconds: 2, now: 1)
    let restarted = try EndpointLogStreamOutbox(location: location, signingKey: key)
    let batch = try #require(await restarted.pendingBatch(now: 1))
    #expect(batch.firstSequence == 1)
    #expect(batch.lastSequence == 2)
    #expect(batch.recordCount == 2)
}

@Test("capacity uses generated record bound and evicts debug then info then error deterministically")
func deterministicCapacityEviction() async throws {
    let location = try populatedLocation()
    let box = try EndpointLogStreamOutbox(location: location, signingKey: TestKey())
    try await box.record(record(.catalogueRequestFailed), atUnixNanoseconds: 1, now: 1)
    try await box.record(record(.catalogueRequestFailed), atUnixNanoseconds: 2, now: 1)
    try await box.record(record(.catalogueRequestFailed), atUnixNanoseconds: 3, now: 1)
    #expect(try await box.retainedRecordCount() == EndpointLogStreamLimitsV1.outboxRecords)
    let losses = try await box.losses()
    #expect(losses.map(\.firstSequence) == ["1", "2", "3"])
    #expect(losses.map(\.severity) == [.debug, .info, .error])
    #expect(losses.allSatisfy { $0.reason == .bufferPressure })
    #expect(try await box.deliveryHealth().state == .backpressure)
}

@Test("bulk loss advances every dropped sequence in one durable interval")
func bulkLossPreservesDroppedRecordCount() async throws {
    let fsync = EndpointLogFsyncCalls(failingAt: .max)
    let box = try EndpointLogStreamOutbox(
        location: try temporaryDirectory().appendingPathComponent("outbox.json"),
        signingKey: TestKey(),
        fsyncCall: { descriptor in fsync.call(descriptor) }
    )
    try await box.apply(configuration: enabled(), now: 1)
    let recorder = await box.makeRecorder(now: { 1 }, unixNanoseconds: { 1 })
    let beforeBulkLoss = fsync.count

    try await recorder.recordLoss(record(.catalogueRequestFailed), count: 3)
    #expect(fsync.count == beforeBulkLoss + 2)
    try await recorder.record(record(.daemonStarted))

    let losses = try await box.losses()
    #expect(losses.count == 1)
    #expect(losses.first?.firstSequence == "1")
    #expect(losses.first?.lastSequence == "3")
    let pending = try #require(await box.pendingBatch(now: 1))
    #expect(pending.firstSequence == 4)
    #expect(pending.lastSequence == 4)
}

@Test("pending batches reuse exact gzip bytes and freeze their loss snapshot")
func immutableBatchAndLossSnapshot() async throws {
    let location = try populatedLocation()
    let key = TestKey()
    let box = try EndpointLogStreamOutbox(location: location, signingKey: key)
    try await box.record(record(.catalogueRequestFailed), atUnixNanoseconds: 1, now: 1)
    let first = try #require(await box.pendingBatch(now: 1))
    let retry = try #require(await box.pendingBatch(now: 2))
    #expect(first == retry)
    #expect(key.purposes == [.endpointLogBatchV1])
    try await box.record(record(.catalogueRequestFailed), atUnixNanoseconds: 2, now: 1)
    #expect(try await box.losses().count > first.lossIntervals.count)
    try await box.apply(outcome: .accepted(batchID: first.batchID, firstSequence: first.firstSequence, lastSequence: first.lastSequence))
    #expect(try await box.losses().count == 1)
    #expect(try await box.deliveryHealth().lastAcknowledgedSequence == first.lastSequence)
}

@Test("suspended signing freezes its records across full-capacity admission and restart")
func signingReservationFreezesCapacityEviction() async throws {
    let location = try populatedLocation()
    let key = SuspendingSigningKey()
    let box = try EndpointLogStreamOutbox(location: location, signingKey: key)

    let signing = Task { try await box.pendingBatch(now: 1) }
    await key.waitUntilSigningStarts()

    try await box.record(record(.daemonStarted), atUnixNanoseconds: 10_001, now: 1)
    let persisted = try #require(
        JSONSerialization.jsonObject(with: Data(contentsOf: location)) as? [String: Any]
    )
    let signingState = try #require(persisted["signing"] as? [String: Any])
    let signingSequences = try #require(signingState["recordSequences"] as? [NSNumber])
        .map(\.uint64Value)
    #expect(!signingSequences.isEmpty)
    #expect(signingSequences == Array(1...signingSequences.count).map(UInt64.init))
    let persistedRecords = try #require(persisted["records"] as? [[String: Any]])
        .compactMap { ($0["sequence"] as? NSNumber)?.uint64Value }
    #expect(persistedRecords.contains(1))
    #expect(persistedRecords.count == EndpointLogStreamLimitsV1.outboxRecords)

    await key.releaseSigning()
    let first = try #require(try await signing.value)
    let restarted = try EndpointLogStreamOutbox(location: location, signingKey: TestKey())
    #expect(try await restarted.pendingBatch(now: 2) == first)
    #expect(first.firstSequence == 1)
    #expect(first.recordCount == UInt64(signingSequences.count))
}

@Test("duplicate receipts for an accepted batch do not inspect or mutate a newer batch")
func duplicateReceiptDoesNotRefuseNewerBatch() async throws {
    let box = try outbox()
    try await box.apply(configuration: enabled(), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    let first = try #require(await box.pendingBatch(now: 1))
    try await box.apply(outcome: .accepted(
        batchID: first.batchID,
        firstSequence: first.firstSequence,
        lastSequence: first.lastSequence
    ))

    try await box.record(record(.policyConverged), atUnixNanoseconds: 2, now: 1)
    let newer = try #require(await box.pendingBatch(now: 2))
    try await box.apply(outcome: .transportRetrying)
    let healthBeforeDuplicate = try await box.deliveryHealth()

    try await box.apply(outcome: .accepted(
        batchID: first.batchID,
        firstSequence: first.firstSequence,
        lastSequence: first.lastSequence
    ))
    #expect(try await box.pendingBatch(now: 3) == newer)
    #expect(try await box.deliveryHealth() == healthBeforeDuplicate)
    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.losses().isEmpty)

    try await box.apply(outcome: .replayed(
        batchID: first.batchID,
        firstSequence: first.firstSequence,
        lastSequence: first.lastSequence
    ))
    #expect(try await box.pendingBatch(now: 3) == newer)
    #expect(try await box.deliveryHealth() == healthBeforeDuplicate)
    #expect(try await box.retainedRecordCount() == 1)
}

@Test("recorder-only construction preserves a live signing reservation")
func recorderOnlyConstructionPreservesSigningReservation() async throws {
    let directory = try temporaryDirectory()
    let location = directory.appendingPathComponent("outbox.json")
    let key = SuspendingSigningKey()
    let box = try EndpointLogStreamOutbox(location: location, signingKey: key)
    try await box.apply(configuration: enabled(), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)

    let signing = Task { try await box.pendingBatch(now: 1) }
    await key.waitUntilSigningStarts()
    _ = try EndpointLogStreamOutbox.makeRecorder(
        location: location,
        now: { 1 },
        unixNanoseconds: { 1 }
    )

    await key.releaseSigning()
    let pending = try #require(try await signing.value)
    let reloaded = try EndpointLogStreamOutbox(location: location, signingKey: TestKey())
    #expect(try await reloaded.pendingBatch(now: 2) == pending)
}

@Test("loss admitted while signing remains pending is not retired by the earlier receipt")
func signingWindowKeepsPostSnapshotLossPending() async throws {
    let key = SuspendingSigningKey()
    let box = try outbox(key: key)
    try await box.apply(configuration: enabled(), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    try await box.recordLoss(.debug, now: 1)

    let signing = Task { try await box.pendingBatch(now: 1) }
    await key.waitUntilSigningStarts()

    try await box.recordLoss(.debug, now: 1)
    await key.releaseSigning()

    let first = try #require(try await signing.value)
    #expect(first.lossIntervals.map(\.firstSequence) == ["2"])
    #expect(first.lossIntervals.map(\.lastSequence) == ["2"])
    let retry = try #require(await box.pendingBatch(now: 2))
    #expect(retry == first)

    try await box.apply(outcome: .accepted(
        batchID: first.batchID,
        firstSequence: first.firstSequence,
        lastSequence: first.lastSequence
    ))
    #expect(try await box.losses().map(\.firstSequence) == ["3"])
    #expect(try await box.losses().map(\.lastSequence) == ["3"])

    try await box.apply(outcome: .accepted(
        batchID: first.batchID,
        firstSequence: first.firstSequence,
        lastSequence: first.lastSequence
    ))
    #expect(try await box.deliveryHealth().state == .healthy)
    #expect(try await box.losses().map(\.firstSequence) == ["3"])

    try await box.record(record(.policyConverged), atUnixNanoseconds: 4, now: 1)
    let later = try #require(await box.pendingBatch(now: 2))
    #expect(later.lossIntervals.map(\.firstSequence) == ["3"])
    #expect(later.lossIntervals.map(\.lastSequence) == ["3"])
}

@Test("an expired signing reservation is replaced and cannot be completed by its late signer")
func expiredSigningReservationIsReplacedSafely() async throws {
    let key = ExpiringSigningKey()
    let box = try outbox(key: key)
    try await box.apply(configuration: enabled(), now: 1)
    let expiredAt = 1 + UInt64(EndpointLogStreamLimitsV1.retryMaximumDelaySeconds) + 1
    // Keep the record younger than the batch-age limit at the retry probe so
    // this test isolates signing-reservation expiry.
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: expiredAt)

    let firstSigning = Task { try await box.pendingBatch(now: 1) }
    await key.waitUntilFirstSigningStarts()

    let replacementSigning = Task { try await box.pendingBatch(now: expiredAt) }
    let lateFirst = Task {
        let result = try await firstSigning.value
        await key.releaseReplacementSigning()
        return result
    }

    let replacement: EndpointLogPendingBatch
    do {
        replacement = try #require(await replacementSigning.value)
    } catch {
        await key.releaseFirstSigning()
        _ = try? await lateFirst.value
        throw error
    }

    let stale = try await lateFirst.value
    #expect(stale == nil)
    #expect(try await box.pendingBatch(now: expiredAt) == replacement)

    try await box.apply(outcome: .accepted(
        batchID: replacement.batchID,
        firstSequence: replacement.firstSequence,
        lastSequence: replacement.lastSequence
    ))
    #expect(try await box.retainedRecordCount() == 0)
}

@Test("a failed batch write before clock correction cannot stall delivery on the corrected clock")
func clockCorrectionAfterFailedBatchWrite() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let calls = EndpointLogFsyncCalls(failingAt: .max)
    let key = SuspendingSigningKey()
    let box = try EndpointLogStreamOutbox(
        location: directory.appendingPathComponent("outbox.json"),
        signingKey: key,
        fsyncCall: { calls.call($0) }
    )
    try await box.apply(configuration: enabled(until: 5_000), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 3_601)
    let pending = Task { try await box.pendingBatch(now: 3_601) }
    await key.waitUntilSigningStarts()
    // The reservation is durable. Only the write of the signed batch fails.
    calls.failNext()
    await key.releaseSigning()
    await #expect(throws: EndpointLogStreamError.persistence) { _ = try await pending.value }

    let recovered = try #require(await box.pendingBatch(now: 2))
    #expect(recovered.firstSequence == 1)
    #expect(recovered.recordCount == 1)
    #expect(try await box.pendingBatch(now: 3) == recovered)
}

@Test("an orphaned signing reservation is cleared when the outbox restarts")
func restartClearsOrphanedSigningReservation() async throws {
    let directory = try temporaryDirectory()
    let location = directory.appendingPathComponent("outbox.json")
    let key = SuspendingSigningKey()
    let original = try EndpointLogStreamOutbox(location: location, signingKey: key)
    try await original.apply(configuration: enabled(), now: 1)
    try await original.recordLoss(.debug, now: 1)
    try await original.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)

    let staleSigning = Task { try await original.pendingBatch(now: 1) }
    await key.waitUntilSigningStarts()

    let restarted: EndpointLogStreamOutbox
    let restartedPending: EndpointLogPendingBatch?
    do {
        let persisted = try JSONSerialization.jsonObject(
            with: Data(contentsOf: location)
        ) as? [String: Any]
        #expect(persisted?["signing"] != nil)

        restarted = try EndpointLogStreamOutbox(location: location, signingKey: key)
        restartedPending = try await restarted.pendingBatch(now: 1)
    } catch {
        await key.releaseSigning()
        _ = try? await staleSigning.value
        throw error
    }

    await key.releaseSigning()
    let staleResult = try await staleSigning.value
    let freshBatch = try #require(restartedPending)
    #expect(freshBatch.recordCount == 1)
    #expect(freshBatch.lossIntervals.map(\.firstSequence) == ["1"])
    #expect(freshBatch.lossIntervals.map(\.lastSequence) == ["1"])
    #expect(staleResult == freshBatch)
    #expect(try await restarted.pendingBatch(now: 2) == freshBatch)
    #expect(try await restarted.retainedRecordCount() == 1)
    #expect(try await restarted.losses().map(\.firstSequence) == ["1"])

    try await restarted.apply(outcome: .accepted(
        batchID: freshBatch.batchID,
        firstSequence: freshBatch.firstSequence,
        lastSequence: freshBatch.lastSequence
    ))
    #expect(try await restarted.retainedRecordCount() == 0)
    #expect(try await restarted.losses().isEmpty)
}

@Test("signing failure preserves affected records and remains retryable")
func signingFailure() async throws {
    let box = try outbox(key: FailingKey())
    try await box.apply(configuration: enabled(), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    #expect(try await box.pendingBatch(now: 1) == nil)
    #expect(try await box.pendingBatch(now: 2) == nil)
    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.losses().isEmpty)
    #expect(try await box.deliveryHealth().state == .signingUnavailable)
}

@Test("a high-S signer is normalized before the immutable endpoint batch is persisted")
func highSSignatureIsNormalized() async throws {
    let key = HighSKey()
    let box = try outbox(key: key)
    try await box.apply(configuration: enabled(), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    let pending = try #require(await box.pendingBatch(now: 1))
    let envelope = try JSONDecoder().decode(EndpointLogBatchEnvelopeV1.self, from: gunzip(pending.requestBytes))
    let highSignature = try #require(key.highSignature)
    let normalizedSignature = try DeviceAuthenticationProtocolV2.normalizeP1363Signature(base64URL(highSignature))
    #expect(try DeviceAuthenticationProtocolV2.validateP1363Signature(envelope.signature.value).count == EndpointLogStreamLimitsV1.p1363SignatureBytes)
    #expect(envelope.signature.value == normalizedSignature)
    #expect(envelope.signature.value != base64URL(highSignature))
}

@Test("receipts retire exactly their batch and all root transport health outcomes are explicit")
func outcomesAndExactAcknowledgement() async throws {
    let box = try outbox()
    try await box.apply(configuration: enabled(), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    let batch = try #require(await box.pendingBatch(now: 1))
    try await box.apply(outcome: .authenticationUnavailable)
    #expect(try await box.deliveryHealth().state == .authenticationUnavailable)
    try await box.apply(outcome: .transportRetrying)
    #expect(try await box.deliveryHealth().state == .transportRetrying)
    try await box.apply(outcome: .accepted(batchID: batch.batchID, firstSequence: batch.firstSequence, lastSequence: batch.lastSequence))
    #expect(try await box.retainedRecordCount() == 0)
    #expect(try await box.deliveryHealth().state == .healthy)

    try await box.record(record(.catalogueRequestFailed), atUnixNanoseconds: 2, now: 1)
    let refused = try #require(await box.pendingBatch(now: 1))
    try await box.apply(outcome: .accepted(batchID: refused.batchID, firstSequence: refused.firstSequence, lastSequence: refused.lastSequence + 1))
    #expect(try await box.retainedRecordCount() == 0)
    #expect(try await box.losses().contains(where: { $0.reason == .serverRefused }))
    #expect(try await box.deliveryHealth().state == .terminalRefusal)
}

@Test("corrupt and unsafe persisted state fail closed without sequence reset")
func unsafePersistedStateFailsClosed() async throws {
    let directory = try temporaryDirectory()
    let corrupt = directory.appendingPathComponent("corrupt.json")
    try Data("not-json".utf8).write(to: corrupt)
    try setMode(corrupt, S_IRUSR | S_IWUSR)
    #expect(throws: EndpointLogStreamError.persistence) {
        _ = try EndpointLogStreamOutbox(location: corrupt, signingKey: TestKey())
    }

    let unsafe = directory.appendingPathComponent("unsafe.json")
    try FileManager.default.createSymbolicLink(atPath: unsafe.path, withDestinationPath: corrupt.path)
    #expect(throws: EndpointLogStreamError.persistence) {
        _ = try EndpointLogStreamOutbox(location: unsafe, signingKey: TestKey())
    }
}

@Test("a contended outbox lock fails immediately instead of waiting behind another process")
func contendedLockFailsClosed() throws {
    let directory = try temporaryDirectory()
    let location = directory.appendingPathComponent("outbox.json")
    let lock = directory.appendingPathComponent(".outbox.json.lock")
    let descriptor = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { _ = close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
    defer { _ = flock(descriptor, LOCK_UN) }
    #expect(throws: EndpointLogStreamError.lockContended) {
        _ = try EndpointLogStreamOutbox(location: location, signingKey: TestKey())
    }
}

@Test("a producer keeps a 1000-record batch below the generated structural node bound")
func producerHonoursStructuralNodeBound() async throws {
    let box = try outbox()
    try await box.apply(configuration: enabled(), now: 1)
    for sequence in 1...EndpointLogStreamLimitsV1.batchRecords {
        try await box.record(record(.daemonStarted), atUnixNanoseconds: UInt64(sequence), now: 1)
    }
    let pending = try #require(await box.pendingBatch(now: 1))
    #expect(pending.recordCount < UInt64(EndpointLogStreamLimitsV1.batchRecords))
    #expect(pending.recordCount > 0)
    #expect(try await box.losses().isEmpty)
}

@Test("maximum alternating loss ledger compacts until a nonempty legal batch fits")
func alternatingLossLedgerPublishesWithinGeneratedLimits() async throws {
    let entries = (0..<EndpointLogStreamLimitsV1.lossLedgerEntries).map { offset in
        lossJSON(
            first: offset * 2 + 1,
            last: offset * 2 + 1,
            identifier: UUID(),
            severity: offset.isMultiple(of: 2) ? "debug" : "error",
            reason: offset.isMultiple(of: 2) ? "buffer-pressure" : "batch-expired"
        )
    }
    let box = try EndpointLogStreamOutbox(
        location: try populatedLocation(losses: entries),
        signingKey: TestKey()
    )
    let pending = try #require(await box.pendingBatch(now: 1))
    let envelopeBytes = try gunzip(pending.requestBytes)
    #expect(envelopeBytes.count <= EndpointLogStreamLimitsV1.outerIngressBytes)
    #expect(pending.recordCount > 0)
    #expect(pending.lossIntervals.count < EndpointLogStreamLimitsV1.lossLedgerEntries)
    let envelope = try JSONSerialization.jsonObject(with: envelopeBytes)
    #expect(jsonNodeCount(envelope) <= EndpointLogStreamLimitsV1.aggregateJsonNodes)
    #expect(jsonDepth(envelope) <= EndpointLogStreamLimitsV1.nestingDepth)
    #expect(pending.lossIntervals.first?.firstSequence == "1")
    #expect(pending.lossIntervals.last?.lastSequence != nil)
}

@Test("sequence overflow preserves records and does not release without accounting")
func sequenceOverflowPreservesState() async throws {
    let location = try populatedLocation(nextSequence: UInt64.max)
    let box = try EndpointLogStreamOutbox(location: location, signingKey: TestKey())
    await #expect(throws: EndpointLogStreamError.persistence) {
        try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    }
    #expect(try await box.retainedRecordCount() == EndpointLogStreamLimitsV1.outboxRecords)
    #expect(try await box.losses().isEmpty)
}

@Test("unbounded local fields cannot make the closed-vocabulary record oversized")
func localFieldsCannotReachRecordOversize() async throws {
    let box = try outbox()
    try await box.apply(configuration: enabled(), now: 1)
    let oversizedLocalValue = String(
        repeating: "x",
        count: EndpointLogStreamLimitsV1.batchBytes + 1
    )
    try await box.record(
        record(
            .catalogueRequestFailed,
            digest: oversizedLocalValue,
            packageIdentifier: oversizedLocalValue
        ),
        atUnixNanoseconds: 1,
        now: 1
    )

    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.losses().isEmpty)
    let batch = try #require(await box.pendingBatch(now: 1))
    #expect(batch.requestBytes.count <= EndpointLogStreamLimitsV1.outerIngressBytes)
    let body = try gunzip(batch.requestBytes)
    #expect(!body.contains(Data(oversizedLocalValue.prefix(1024).utf8)))
}

@Test("signed gzip ingress boundary preserves material at one byte over")
func signedGzipIngressBoundaryPreservesBatch() async throws {
    let limit = EndpointLogStreamLimitsV1.outerIngressBytes
    for bodySize in [limit, limit + 1] {
        let box = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox-\(bodySize).json"),
            signingKey: TestKey(),
            fileOperations: boundaryFileOperations(bodySize: bodySize)
        )
        try await box.apply(configuration: enabled(), now: 1)
        try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)

        if bodySize == limit {
            let pending = try #require(await box.pendingBatch(now: 1))
            #expect(pending.requestBytes.count == limit)
            #expect(pending.requestBytes.starts(with: Data([0x1F, 0x8B])))
            try await box.apply(outcome: .transportRetrying)
            #expect(try await box.pendingBatch(now: 2) == pending)
            #expect(try await box.retainedRecordCount() == 1)
            #expect(try await box.losses().isEmpty)
        } else {
            #expect(try await box.pendingBatch(now: 1) == nil)
            #expect(try await box.retainedRecordCount() == 1)
            #expect(try await box.losses().isEmpty)
            #expect(try await box.deliveryHealth().state == .backpressure)
            #expect(try await box.pendingBatch(now: 2) == nil)
            #expect(try await box.retainedRecordCount() == 1)
            #expect(try await box.losses().isEmpty)
        }
    }
}

@Test("inactive daemon records and loss counts need no outbox write")
func inactiveRecordsDoNotRequireDiskSpace() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let location = directory.appendingPathComponent("outbox.json")
    let owner = try EndpointLogStreamOutbox(location: location, signingKey: TestKey())
    let box = try EndpointLogStreamOutbox(
        location: location,
        signingKey: TestKey(),
        fileOperations: .init(
            write: { _, _ in throw EndpointLogStreamError.persistence },
            rename: { renameat($0, $1, $2, $3) },
            lock: { flock($0, LOCK_EX | LOCK_NB) },
            fsync: { Darwin.fsync($0) }
        )
    )
    let recorder = await box.makeRecorder(now: { 10 }, unixNanoseconds: { 7 })
    let event = record(.daemonStarted)
    try await recorder.record(event)
    try await owner.apply(configuration: enabled(until: 10), now: 1)
    try await recorder.recordLoss(event, count: 3)
    try await owner.apply(
        configuration: .init(state: .disabled, issuedAt: 9, expiresAt: 20, retentionClass: .diagnostic),
        now: 10
    )
    try await recorder.record(event)
    try await recorder.recordLoss(event, count: 2)

    try await owner.apply(configuration: enabled(until: 20), now: 10)
    await #expect(throws: EndpointLogStreamError.persistence) { try await recorder.record(event) }
    await #expect(throws: EndpointLogStreamError.persistence) { try await recorder.recordLoss(event, count: 1) }
    #expect(try await owner.retainedRecordCount() == 0)
    #expect(try await owner.losses().isEmpty)
}

@Test("write rename fsync and lock failures preserve prior durable state")
func injectedPersistenceFailuresPreserveState() async throws {
    let directory = try temporaryDirectory()
    let location = directory.appendingPathComponent("outbox.json")
    let baseline = try EndpointLogStreamOutbox(location: location, signingKey: TestKey())
    try await baseline.apply(configuration: enabled(), now: 1)
    try await baseline.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    let baselineCount = try await baseline.retainedRecordCount()

    let writeFailure = EndpointLogStreamFileOperations(
        write: { _, _ in throw EndpointLogStreamError.persistence },
        rename: { renameat($0, $1, $2, $3) },
        lock: { flock($0, LOCK_EX | LOCK_NB) },
        fsync: { Darwin.fsync($0) }
    )
    let writeBox = try EndpointLogStreamOutbox(
        location: location,
        signingKey: TestKey(),
        fileOperations: writeFailure
    )
    await #expect(throws: EndpointLogStreamError.persistence) {
        try await writeBox.record(record(.policyConverged), atUnixNanoseconds: 2, now: 1)
    }
    #expect(try await writeBox.retainedRecordCount() == baselineCount)

    let renameFailure = EndpointLogStreamFileOperations(
        write: { data, descriptor in try writeTestData(data, to: descriptor) },
        rename: { _, _, _, _ in -1 },
        lock: { flock($0, LOCK_EX | LOCK_NB) },
        fsync: { Darwin.fsync($0) }
    )
    let renameBox = try EndpointLogStreamOutbox(
        location: location,
        signingKey: TestKey(),
        fileOperations: renameFailure
    )
    await #expect(throws: EndpointLogStreamError.persistence) {
        try await renameBox.record(record(.policyConverged), atUnixNanoseconds: 2, now: 1)
    }
    #expect(try await renameBox.retainedRecordCount() == baselineCount)

    let fsyncCalls = EndpointLogFsyncCalls(failingAt: 1)
    let fsyncFailure = EndpointLogStreamFileOperations(
        write: { data, descriptor in try writeTestData(data, to: descriptor) },
        rename: { renameat($0, $1, $2, $3) },
        lock: { flock($0, LOCK_EX | LOCK_NB) },
        fsync: { descriptor in fsyncCalls.call(descriptor) }
    )
    let fsyncBox = try EndpointLogStreamOutbox(
        location: location,
        signingKey: TestKey(),
        fileOperations: fsyncFailure
    )
    await #expect(throws: EndpointLogStreamError.persistence) {
        try await fsyncBox.record(record(.policyConverged), atUnixNanoseconds: 2, now: 1)
    }
    #expect(try await fsyncBox.retainedRecordCount() == baselineCount)

    let lockFailure = EndpointLogStreamFileOperations(
        write: { data, descriptor in try writeTestData(data, to: descriptor) },
        rename: { renameat($0, $1, $2, $3) },
        lock: { _ in -1 },
        fsync: { Darwin.fsync($0) }
    )
    #expect(throws: EndpointLogStreamError.persistence) {
        _ = try EndpointLogStreamOutbox(
            location: location,
            signingKey: TestKey(),
            fileOperations: lockFailure
        )
    }
    #expect(try await baseline.retainedRecordCount() == baselineCount)
}

@Test("receipt application persistence failure permits exact replay")
func receiptApplicationPersistenceFailureReplaysExactBatch() async throws {
    let fsyncCalls = EndpointLogFsyncCalls(failingAt: .max)
    let location = try temporaryDirectory().appendingPathComponent("outbox.json")
    let operations = EndpointLogStreamFileOperations(
        write: { data, descriptor in try writeTestData(data, to: descriptor) },
        rename: { renameat($0, $1, $2, $3) },
        lock: { flock($0, LOCK_EX | LOCK_NB) },
        fsync: { descriptor in fsyncCalls.call(descriptor) }
    )
    let box = try EndpointLogStreamOutbox(
        location: location,
        signingKey: TestKey(),
        fileOperations: operations
    )
    try await box.apply(configuration: enabled(), now: 1)
    try await box.record(record(.daemonStarted), atUnixNanoseconds: 1, now: 1)
    let first = try #require(await box.pendingBatch(now: 1))
    fsyncCalls.failNext()
    await #expect(throws: EndpointLogStreamError.persistence) {
        try await box.apply(outcome: .accepted(
            batchID: first.batchID,
            firstSequence: first.firstSequence,
            lastSequence: first.lastSequence
        ))
    }
    let replay = try #require(await box.pendingBatch(now: 2))
    #expect(replay == first)
}

@Test("a directory sync failure after publish is reported as persistence failure")
func directorySyncFailureIsReported() async throws {
    let calls = EndpointLogFsyncCalls(failingAt: 2)
    let box = try EndpointLogStreamOutbox(
        location: try temporaryDirectory().appendingPathComponent("outbox.json"),
        signingKey: TestKey(),
        fsyncCall: { descriptor in calls.call(descriptor) }
    )
    await #expect(throws: EndpointLogStreamError.persistence) {
        try await box.apply(configuration: enabled(), now: 1)
    }
    #expect(calls.count == 2)
}

@Test("post-rename directory-sync ambiguity resolves to one containment representation")
func containmentPostRenameAmbiguityDoesNotDuplicateOrMarkRecordedDataLost() async throws {
    let directory = try temporaryDirectory()
    let location = directory.appendingPathComponent("outbox.json")
    let calls = ContainmentPostRenameFailureOperations(failingRenameOrdinal: 3)
    let box = try EndpointLogStreamOutbox(
        location: location,
        signingKey: TestKey(),
        fileOperations: calls.operations
    )
    try await box.apply(configuration: enabled(), now: 1)
    let operation = ContainmentEndpointLogOperation(
        id: UUID(),
        records: [record(.containmentStarted)],
        losses: [],
        firstObservedAtUnixNanoseconds: 10,
        lastObservedAtUnixNanoseconds: 20
    )

    try await box.recordContainment(operation, atUnixNanoseconds: 20, now: 1)
    try await box.recordContainment(operation, atUnixNanoseconds: 20, now: 1)

    #expect(calls.didInjectFailure)
    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.losses().isEmpty)
    #expect(try await box.containmentDiscardMarkers().isEmpty)
}

@Test("an initial marker rename ambiguity is not acknowledged from reload visibility")
func containmentInitialMarkerAmbiguityDoesNotAcknowledgeDurability() async throws {
    let directory = try temporaryDirectory()
    let location = directory.appendingPathComponent("outbox.json")
    let calls = ContainmentPostRenameFailureOperations(failingRenameOrdinal: 2)
    let box = try EndpointLogStreamOutbox(
        location: location,
        signingKey: TestKey(),
        fileOperations: calls.operations
    )
    try await box.apply(configuration: enabled(), now: 1)
    let operation = ContainmentEndpointLogOperation(
        id: UUID(),
        records: [record(.containmentStarted)],
        losses: [],
        firstObservedAtUnixNanoseconds: 10,
        lastObservedAtUnixNanoseconds: 20
    )
    let acknowledgement = ContainmentMarkerAcknowledgement()

    await #expect(throws: EndpointLogStreamError.persistence) {
        try await box.recordContainment(operation, markerInstalled: {
            acknowledgement.markInstalled()
        }, atUnixNanoseconds: 20, now: 1)
    }

    #expect(calls.didInjectFailure)
    #expect(!acknowledgement.wasInstalled)
}

@Test("containment operation identity cannot be reused for different content")
func containmentOperationIdentityRejectsDifferentContent() async throws {
    let box = try outbox()
    try await box.apply(configuration: enabled(), now: 1)
    let identifier = UUID()
    let first = ContainmentEndpointLogOperation(
        id: identifier,
        records: [record(.containmentStarted)],
        losses: [],
        firstObservedAtUnixNanoseconds: 10,
        lastObservedAtUnixNanoseconds: 20
    )
    let different = ContainmentEndpointLogOperation(
        id: identifier,
        records: [record(.containmentTerminal)],
        losses: [],
        firstObservedAtUnixNanoseconds: 10,
        lastObservedAtUnixNanoseconds: 20
    )
    try await box.recordContainment(first, atUnixNanoseconds: 20, now: 1)

    await #expect(throws: EndpointLogStreamError.persistence) {
        try await box.recordContainment(different, atUnixNanoseconds: 20, now: 1)
    }

    #expect(try await box.retainedRecordCount() == 1)
    #expect(try await box.containmentDiscardMarkers().isEmpty)
}

@Test("loss-ledger overflow deterministically widens coverage instead of forgetting intervals")
func lossLedgerOverflowWidensCoverage() async throws {
    let entries = (0..<EndpointLogStreamLimitsV1.lossLedgerEntries).map { offset in
        let sequence = offset * 2 + 1
        return lossJSON(first: sequence, last: sequence, identifier: UUID())
    }
    let box = try EndpointLogStreamOutbox(location: try populatedLocation(losses: entries), signingKey: TestKey())
    try await box.record(record(.catalogueRequestFailed), atUnixNanoseconds: 1, now: 1)
    let losses = try await box.losses()
    #expect(losses.count == EndpointLogStreamLimitsV1.lossLedgerEntries)
    #expect(losses.first?.firstSequence == "1")
    #expect(losses.first?.lastSequence == "3")
    #expect(losses.first?.reason == .bufferPressure)
}

@Test("seven-frame signing bytes match the pinned endpoint-log vector")
func signingVector() throws {
    let loss = try #require(Data(hex: "deebf9c23ed538259af355719968ea3ef064f4189298e3ca0bc29b4744f03790"))
    let payload = try #require(Data(hex: "e7d43ff663fa1cbe9025b9a20a26a443c30d916974b1654b7b8a1523fec9b1de"))
    let actual = try endpointLogBatchSignedBytesV1(schemaID: EndpointLogStreamV1Constants.batchSchemaId, batchID: "8f6c9d84-2b30-4bc8-9bea-7fd469625160", first: 41, last: 42, count: 2, lossDigest: loss, payloadDigest: payload)
    #expect(actual.hexEncodedString() == "002a75726e3a627265776d646d3a70726f746f636f6c3a656e64706f696e742d6c6f672d62617463683a763100108f6c9d842b304bc89bea7fd469625160000800000000000000290008000000000000002a000800000000000000020020deebf9c23ed538259af355719968ea3ef064f4189298e3ca0bc29b4744f037900020e7d43ff663fa1cbe9025b9a20a26a443c30d916974b1654b7b8a1523fec9b1de")
}

private func enabled(until: UInt64 = 1_000) -> EndpointLogStreamConfigurationV1 {
    .init(state: .enabled, issuedAt: 1, expiresAt: until, retentionClass: .diagnostic)
}

private func record(
    _ event: BrewMDMEndpointLogEvent,
    cause: BrewMDMEndpointLogCause? = nil,
    digest: String? = nil,
    packageIdentifier: String? = nil
) -> BrewMDMEndpointLogRecord {
    .init(component: .daemon, event: event, cause: cause, digest: digest, packageIdentifier: packageIdentifier)
}

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: S_IRWXU])
    return directory
}

private func outbox(key: any DeviceIdentitySigningKey = TestKey()) throws -> EndpointLogStreamOutbox {
    try .init(location: try temporaryDirectory().appendingPathComponent("outbox.json"), signingKey: key)
}

private func populatedLocation(
    losses: [[String: Any]] = [],
    nextSequence: UInt64? = nil
) throws -> URL {
    let directory = try temporaryDirectory()
    let location = directory.appendingPathComponent("outbox.json")
    let total = EndpointLogStreamLimitsV1.outboxRecords
    let records = (1...total).map { sequence -> [String: Any] in
        let severity: String
        let number: UInt64
        if sequence == 1 { severity = "debug"; number = 5 }
        else if sequence == 2 { severity = "info"; number = 9 }
        else { severity = "error"; number = 17 }
        return [
            "sequence": sequence,
            "severity": severity,
            "record": ["timeUnixNano": "1", "severityNumber": number, "severityText": severity.uppercased(), "attributes": []],
            "acceptedAt": 1,
        ]
    }
    let state: [String: Any] = [
        "configuration": enabledJSON(),
        "nextSequence": nextSequence ?? UInt64(total + 1),
        "records": records,
        "losses": losses,
        "batch": NSNull(),
        "lastAcknowledgedSequence": 0,
        "health": "healthy",
    ]
    try JSONSerialization.data(withJSONObject: state).write(to: location)
    try setMode(location, S_IRUSR | S_IWUSR)
    return location
}

private func lossJSON(
    first: Int,
    last: Int,
    identifier: UUID,
    severity: String = "debug",
    reason: String = "buffer-pressure"
) -> [String: Any] {
    [
        "identifier": identifier.uuidString.lowercased(),
        "interval": [
            "firstSequence": String(first),
            "lastSequence": String(last),
            "severity": severity,
            "reason": reason,
        ],
    ]
}

private func enabledJSON() -> [String: Any] {
    [
        "schemaId": EndpointLogStreamV1Constants.configurationSchemaId,
        "protocolVersion": EndpointLogStreamV1Constants.protocolVersion,
        "state": "enabled",
        "issuedAt": 1,
        "expiresAt": 1_000,
        "retentionClass": "diagnostic",
    ]
}

private func setMode(_ location: URL, _ mode: mode_t) throws {
    guard chmod(location.path, mode) == 0 else { throw POSIXError(.EPERM) }
}

private final class TestKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()
    private(set) var messages = [Data]()
    private(set) var purposes = [DeviceIdentitySigningPurpose]()

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
    func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
        messages.append(message)
        purposes.append(purpose)
        return try key.signature(for: message).rawRepresentation
    }
}

private actor SuspendingSigningKey: DeviceIdentitySigningKey {
    nonisolated let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()
    private var startWaiters = [CheckedContinuation<Void, Never>]()
    private var signingContinuation: CheckedContinuation<Void, Never>?
    private var suspendsFirstSigning = true

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }

    func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
        guard purpose == .endpointLogBatchV1 else { throw DeviceIdentityError.signingFailed }
        guard suspendsFirstSigning else { return try key.signature(for: message).rawRepresentation }
        suspendsFirstSigning = false
        await withCheckedContinuation { continuation in
            signingContinuation = continuation
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        return try key.signature(for: message).rawRepresentation
    }

    func waitUntilSigningStarts() async {
        if signingContinuation != nil { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseSigning() {
        signingContinuation?.resume()
        signingContinuation = nil
    }
}

private actor ExpiringSigningKey: DeviceIdentitySigningKey {
    nonisolated let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()
    private var firstStartWaiters = [CheckedContinuation<Void, Never>]()
    private var firstSigningContinuation: CheckedContinuation<Void, Never>?
    private var replacementSigningContinuation: CheckedContinuation<Void, Never>?
    private var signingCount = 0

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }

    func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
        guard purpose == .endpointLogBatchV1 else { throw DeviceIdentityError.signingFailed }
        signingCount += 1
        switch signingCount {
        case 1:
            let waiters = firstStartWaiters
            firstStartWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { continuation in
                firstSigningContinuation = continuation
            }
        case 2:
            firstSigningContinuation?.resume()
            firstSigningContinuation = nil
            await withCheckedContinuation { continuation in
                replacementSigningContinuation = continuation
            }
        default:
            break
        }
        return try key.signature(for: message).rawRepresentation
    }

    func waitUntilFirstSigningStarts() async {
        if firstSigningContinuation != nil { return }
        await withCheckedContinuation { firstStartWaiters.append($0) }
    }

    func releaseFirstSigning() {
        firstSigningContinuation?.resume()
        firstSigningContinuation = nil
    }

    func releaseReplacementSigning() {
        replacementSigningContinuation?.resume()
        replacementSigningContinuation = nil
    }
}

private final class HighSKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()
    private(set) var highSignature: Data?

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }

    func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
        let signature = try key.signature(for: message).rawRepresentation
        let low = try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            DeviceAuthenticationProtocolV2.normalizeP1363Signature(base64URL(signature)),
            expectedByteCount: EndpointLogStreamLimitsV1.p1363SignatureBytes
        )
        let high = Data(low.prefix(EndpointLogStreamLimitsV1.digestBytes))
            + subtractUnsigned(p256Order, Data(low.suffix(EndpointLogStreamLimitsV1.digestBytes)))
        highSignature = high
        return high
    }
}

private struct FailingKey: DeviceIdentitySigningKey {
    let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    func publicKeyX963() async throws -> Data { throw DeviceIdentityError.publicKeyUnavailable }
    func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data { throw DeviceIdentityError.signingFailed }
}

private final class EndpointLogFsyncCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var failingAt: Int
    private var calls = 0

    init(failingAt: Int) { self.failingAt = failingAt }

    var count: Int { lock.withLock { calls } }

    func call(_ descriptor: Int32) -> Int32 {
        lock.withLock {
            calls += 1
            if calls == failingAt { return -1 }
            return Darwin.fsync(descriptor)
        }
    }

    func failNext() {
        lock.withLock { failingAt = calls + 1 }
    }
}

private final class ContainmentPostRenameFailureOperations: @unchecked Sendable {
    private let lock = NSLock()
    private let failingRenameOrdinal: Int
    private var renameCount = 0
    private var pendingDirectoryFailure = false
    private(set) var didInjectFailure = false

    init(failingRenameOrdinal: Int) {
        self.failingRenameOrdinal = failingRenameOrdinal
    }

    var operations: EndpointLogStreamFileOperations {
        .init(
            write: { data, descriptor in try writeTestData(data, to: descriptor) },
            rename: { [self] fromDirectory, fromName, toDirectory, toName in
                let result = renameat(fromDirectory, fromName, toDirectory, toName)
                if result == 0 {
                    lock.withLock {
                        renameCount += 1
                        pendingDirectoryFailure = renameCount == failingRenameOrdinal
                    }
                }
                return result
            },
            lock: { flock($0, LOCK_EX | LOCK_NB) },
            fsync: { [self] descriptor in
                var status = stat()
                let isDirectory = fstat(descriptor, &status) == 0
                    && (status.st_mode & S_IFMT) == S_IFDIR
                if isDirectory {
                    let fail = lock.withLock {
                        guard pendingDirectoryFailure else { return false }
                        pendingDirectoryFailure = false
                        didInjectFailure = true
                        return true
                    }
                    if fail { return -1 }
                }
                return Darwin.fsync(descriptor)
            }
        )
    }
}

private final class ContainmentMarkerAcknowledgement: @unchecked Sendable {
    private let lock = NSLock()
    private var installed = false

    var wasInstalled: Bool { lock.withLock { installed } }
    func markInstalled() { lock.withLock { installed = true } }
}

private func boundaryFileOperations(bodySize: Int) -> EndpointLogStreamFileOperations {
    .init(
        write: { data, descriptor in try writeTestData(data, to: descriptor) },
        rename: { renameat($0, $1, $2, $3) },
        lock: { flock($0, LOCK_EX | LOCK_NB) },
        fsync: { Darwin.fsync($0) },
        gzip: { data in
            var compressed = try gzipForBoundary(data)
            guard compressed.count <= bodySize else { throw EndpointLogStreamError.persistence }
            compressed.append(Data(repeating: 0, count: bodySize - compressed.count))
            return compressed
        }
    )
}

private func gzipForBoundary(_ data: Data) throws -> Data {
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
            var buffer = [Bytef](repeating: 0, count: 64 * 1024)
            status = buffer.withUnsafeMutableBufferPointer { destination in
                stream.next_out = destination.baseAddress
                stream.avail_out = uInt(destination.count)
                let code = deflate(&stream, Z_FINISH)
                output.append(destination.baseAddress!, count: destination.count - Int(stream.avail_out))
                return code
            }
        } while status == Z_OK
        return status
    }
    guard result == Z_STREAM_END else { throw EndpointLogStreamError.persistence }
    return output
}

private func writeTestData(_ data: Data, to descriptor: Int32) throws {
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

private func jsonNodeCount(_ value: Any) -> Int {
    if let object = value as? [String: Any] {
        return 1 + object.values.reduce(0) { $0 + jsonNodeCount($1) }
    }
    if let array = value as? [Any] {
        return 1 + array.reduce(0) { $0 + jsonNodeCount($1) }
    }
    return 1
}

private func jsonDepth(_ value: Any, containerDepth: Int = 0) -> Int {
    if let object = value as? [String: Any] {
        return object.values.reduce(containerDepth + 1) {
            max($0, jsonDepth($1, containerDepth: containerDepth + 1))
        }
    }
    if let array = value as? [Any] {
        return array.reduce(containerDepth + 1) {
            max($0, jsonDepth($1, containerDepth: containerDepth + 1))
        }
    }
    return containerDepth
}

func gunzip(_ data: Data) throws -> Data {
    var stream = z_stream()
    guard inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        throw POSIXError(.EINVAL)
    }
    defer { inflateEnd(&stream) }
    var output = Data()
    let result: Int32 = try data.withUnsafeBytes { input in
        guard let inputBase = input.bindMemory(to: Bytef.self).baseAddress else { throw POSIXError(.EINVAL) }
        stream.next_in = UnsafeMutablePointer(mutating: inputBase)
        stream.avail_in = uInt(data.count)
        var status: Int32 = Z_OK
        repeat {
            var buffer = [Bytef](repeating: 0, count: EndpointLogStreamLimitsV1.outerIngressBytes)
            status = buffer.withUnsafeMutableBufferPointer { destination in
                stream.next_out = destination.baseAddress
                stream.avail_out = uInt(destination.count)
                let code = inflate(&stream, Z_NO_FLUSH)
                output.append(destination.baseAddress!, count: destination.count - Int(stream.avail_out))
                return code
            }
        } while status == Z_OK
        return status
    }
    guard result == Z_STREAM_END else { throw POSIXError(.EINVAL) }
    return output
}

private extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        self.init()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            append(byte)
            index = next
        }
    }

    func hexEncodedString() -> String { map { String(format: "%02x", $0) }.joined() }
}

private func base64URL(_ value: Data) -> String {
    value.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private let p256Order = Data(hex: "FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551")!

private func subtractUnsigned(_ larger: Data, _ smaller: Data) -> Data {
    var result = Data(repeating: 0, count: larger.count)
    var borrow = 0
    for index in larger.indices.reversed() {
        var value = Int(larger[index]) - Int(smaller[index]) - borrow
        if value < 0 { value += 256; borrow = 1 } else { borrow = 0 }
        result[index] = UInt8(value)
    }
    precondition(borrow == 0)
    return result
}
