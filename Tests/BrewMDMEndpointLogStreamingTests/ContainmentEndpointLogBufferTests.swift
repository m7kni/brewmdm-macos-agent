import BrewMDMDeviceIdentity
@testable import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import BrewMDMProtocol
import CryptoKit
import Darwin
import Dispatch
import Foundation
import OSLog
import Testing

@Test("containment admission stays bounded and preserves overflow cardinality")
func containmentAdmissionIsBounded() async {
    let recorder = TransactionRecorder()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 2
    )

    for offset in 0..<5 {
        buffer.record(containmentRecord("record-\(offset)"))
    }
    await buffer.flush()

    let operation = await recorder.operations.first
    #expect(operation?.records.count == 2)
    #expect(operation?.losses.map(\.count) == [3])
}

@Test("the containment loss bound uses the production 1,000-record batch capacity")
func containmentLossBoundUsesProductionBatchCapacity() async throws {
    #expect(EndpointLogStreamLimitsV1.batchRecords == 1_000)

    let recorder = TransactionRecorder()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder
    )
    for index in 0...EndpointLogStreamLimitsV1.batchRecords {
        buffer.record(containmentRecord("record-\(index)"))
    }

    await buffer.flush()

    let operation = try #require(await recorder.operations.first)
    #expect(operation.records.count == EndpointLogStreamLimitsV1.batchRecords)
    #expect(operation.losses.map(\.count) == [1])
}

@Test("transient durable failure retries one operation within named attempt and wall-clock limits")
func containmentTransientFailureUsesNamedRetryBudget() async {
    let recorder = TransactionRecorder(failuresBeforeSuccess: 2)
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        retryPolicy: .testing(maximumAttempts: 3, wallClockBudget: .seconds(2))
    )
    buffer.record(containmentRecord("one"))

    await buffer.flush()

    #expect(await recorder.attempts == 3)
    #expect(await Set(recorder.operations.map(\.id)).count == 1)
    #expect(ContainmentEndpointLogBuffer.maximumFlushAttempts == 3)
    #expect(ContainmentEndpointLogBuffer.maximumFlushDuration == .milliseconds(250))
}

@Test("a never-returning durability boundary cannot withhold the containment result")
func containmentNeverReturningBoundaryIsBoundedAndMarked() async {
    let recorder = NeverReturningTransactionRecorder()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        retryPolicy: .testing(
            maximumAttempts: 1,
            wallClockBudget: .milliseconds(40),
            attemptTimeout: .milliseconds(30)
        ),
        unixNanoseconds: { 42 }
    )
    buffer.record(containmentRecord("one"))
    let clock = ContinuousClock()
    let started = clock.now

    await buffer.flush()

    #expect(started.duration(to: clock.now) < .seconds(2))
    let marker = await recorder.marker
    #expect(marker?.recordCount == 1)
    #expect(marker?.firstObservedAtUnixNanoseconds == 42)
    #expect(marker?.lastObservedAtUnixNanoseconds == 42)
    await recorder.release()
}

@Test("concurrent arrivals stay bounded and are attributed while a flush is slow")
func containmentConcurrentArrivalsAreAttributedAndBounded() async {
    let recorder = SlowTransactionRecorder()
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 2,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("one"))
    buffer.record(containmentRecord("two"))
    let first = Task { await buffer.flush() }
    await recorder.waitUntilFirstAttempt()

    buffer.record(containmentRecord("three"))
    buffer.record(containmentRecord("four"))
    buffer.record(containmentRecord("five"))
    buffer.record(containmentRecord("six"))
    await buffer.flush()
    await recorder.releaseFirstAttempt()
    await first.value
    await buffer.flush()

    let operations = await recorder.operations
    #expect(operations.count == 1)
    #expect(operations[0].records.map(\.digest) == ["one", "two"])
    #expect(operations[0].losses.isEmpty)
    #expect(fallback.markers.count == 1)
    #expect(fallback.markers.first?.recordCount == 4)
}

@Test("retry exhaustion makes one best-effort structured marker attempt for the complete discard")
func containmentRetryExhaustionAttemptsStructuredMarker() async {
    let recorder = TransactionRecorder(failuresBeforeSuccess: .max)
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 3, wallClockBudget: .seconds(2)),
        unixNanoseconds: { 99 },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("one"))
    buffer.record(containmentRecord("two"))

    await buffer.flush()

    #expect(await recorder.attempts == 3)
    let marker = fallback.markers.first
    #expect(fallback.markers.count == 1)
    #expect(marker?.recordCount == 2)
    #expect(marker?.firstObservedAtUnixNanoseconds == 99)
    #expect(marker?.lastObservedAtUnixNanoseconds == 99)
}

@Test("real shared-store lock contention retries without losing records or overflow")
func containmentRealLockContentionIsRetried() async throws {
    let (outbox, recorder, location) = try await persistentRecorder()
    let lock = location.deletingLastPathComponent().appendingPathComponent(".outbox.json.lock")
    let descriptor = open(lock.path, O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { _ = close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.EIO) }

    // The lock is released by the refused attempts themselves, so no timer
    // has to fire before the retry budget runs out on a busy runner.
    let contended = UnlockAfterRefusalsRecorder(base: recorder, descriptor: descriptor, refusalsBeforeUnlock: 3)
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: contended,
        capacity: 1,
        // The budgets are far beyond a slow runner: the bounds themselves
        // are proved by the deadline and permanent-contention cases.
        retryPolicy: .testing(
            maximumAttempts: 4,
            wallClockBudget: .seconds(60),
            attemptTimeout: .seconds(30)
        )
    )
    buffer.record(containmentRecord("one"))
    buffer.record(containmentRecord("two"))

    await buffer.flush()

    #expect(await contended.refusals == 3)
    #expect(try await outbox.retainedRecordCount() == 1)
    let losses = try await outbox.losses()
    #expect(losses.count == 1)
    #expect(losses.first?.firstSequence == "2")
    #expect(losses.first?.lastSequence == "2")
    #expect(try await outbox.containmentDiscardMarkers().isEmpty)
}

@Test("constructor-time shared-store lock contention retries the production recorder factory")
func containmentConstructorLockContentionIsRetried() async throws {
    let (outbox, _, location) = try await persistentRecorder()
    let lock = location.deletingLastPathComponent().appendingPathComponent(".outbox.json.lock")
    let descriptor = open(lock.path, O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { _ = close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
    let factoryAttempts = RecorderFactoryAttemptSignal()

    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: nil,
        recorderFactory: {
            factoryAttempts.recordAttempt()
            do {
                return try EndpointLogStreamOutbox.makeRecorder(
                    location: location,
                    now: { 1 },
                    unixNanoseconds: { 1 }
                )
            } catch {
                factoryAttempts.recordFailure()
                throw error
            }
        },
        capacity: 1,
        retryPolicy: containmentLockContentionRetryPolicy
    )
    buffer.record(containmentRecord("one"))
    buffer.record(containmentRecord("two"))
    let flushing = Task { await buffer.flush() }
    try await factoryAttempts.waitUntilFirstFailure()
    try await factoryAttempts.waitUntilAttempts(atLeast: 2)
    #expect(factoryAttempts.failures >= 1)
    #expect(factoryAttempts.attempts >= 2)
    _ = flock(descriptor, LOCK_UN)
    await flushing.value

    #expect(try await outbox.retainedRecordCount() == 1)
    let losses = try await outbox.losses()
    #expect(losses.count == 1)
    #expect(losses.first?.firstSequence == "2")
    #expect(losses.first?.lastSequence == "2")
}

@Test("factory persistence failure consumes retries while configured absence does not construct")
func containmentFactoryFailureIsDistinctFromConfiguredAbsence() async {
    let failedFactory = FailingRecorderFactory()
    let failedFallback = CapturingFallbackLossMarker()
    let failedBuffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: nil,
        recorderFactory: { try failedFactory.makeRecorder() },
        retryPolicy: .testing(maximumAttempts: 2, wallClockBudget: .seconds(1)),
        unixNanoseconds: { 19 },
        fallbackLossMarker: { marker in failedFallback.record(marker) }
    )
    failedBuffer.record(containmentRecord("factory-failure"))

    await failedBuffer.flush()

    #expect(failedFactory.attempts == 2)
    #expect(failedFallback.markers.count == 1)

    let unavailableFallback = CapturingFallbackLossMarker()
    let unavailableBuffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: nil,
        retryPolicy: .testing(maximumAttempts: 2, wallClockBudget: .seconds(1)),
        unixNanoseconds: { 20 },
        fallbackLossMarker: { marker in unavailableFallback.record(marker) }
    )
    unavailableBuffer.record(containmentRecord("configured-absence"))

    await unavailableBuffer.flush()

    #expect(unavailableFallback.markers.count == 1)
}

@Test("recorder construction is bounded by the original flush deadline")
func containmentRecorderConstructionSharesFlushDeadline() async {
    let factory = DelayedFailingRecorderFactory(delay: .seconds(1))
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: nil,
        recorderFactory: { try factory.makeRecorder() },
        retryPolicy: .testing(
            maximumAttempts: 1,
            wallClockBudget: .milliseconds(30),
            attemptTimeout: .milliseconds(20)
        )
    )
    buffer.record(containmentRecord("bounded-construction"))
    let clock = ContinuousClock()
    let started = clock.now

    await buffer.flush()

    #expect(started.duration(to: clock.now) < .milliseconds(500))
    #expect(factory.attempts == 1)
}

@Test("exhausted marker admission makes a best-effort structured marker attempt")
func containmentPermanentLockContentionAttemptsFallbackMarker() async throws {
    let (_, recorder, location) = try await persistentRecorder()
    let lock = location.deletingLastPathComponent().appendingPathComponent(".outbox.json.lock")
    let descriptor = open(lock.path, O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { _ = close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 2, wallClockBudget: .milliseconds(100)),
        unixNanoseconds: { 88 },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("one"))
    buffer.record(containmentRecord("two"))

    await buffer.flush()

    _ = flock(descriptor, LOCK_UN)
    let marker = try #require(fallback.markers.first)
    #expect(fallback.markers.count == 1)
    #expect(marker.recordCount == 2)
    #expect(marker.firstObservedAtUnixNanoseconds == 88)
    #expect(marker.lastObservedAtUnixNanoseconds == 88)
}

@Test("only confirmed inactive streaming is diagnostic rather than a loss error")
func containmentMarkerSeverity() {
    #expect(ContainmentEndpointLogBuffer.markerLevel(reason: "stream-inactive") == .debug)
    #expect(ContainmentEndpointLogBuffer.markerLevel(reason: "unconfirmed") == .error)
    #expect(ContainmentEndpointLogBuffer.markerLevel(reason: "buffer-discard") == .error)
}

@Test("an enabled containment stream commits both observation windows before exit")
func containmentTerminalSurvivesExit() async throws {
    let (outbox, _, location) = try await persistentRecorder()
    defer { try? FileManager.default.removeItem(at: location.deletingLastPathComponent()) }
    let observations = LockedContainmentClock([1, 250_000_002])
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: nil,
        recorderFactory: {
            try EndpointLogStreamOutbox.makeRecorder(
                location: location, now: { 2 }, unixNanoseconds: { 250_000_002 }
            )
        },
        retryPolicy: .testing(maximumAttempts: 3, wallClockBudget: .seconds(5), attemptTimeout: .seconds(1)),
        unixNanoseconds: { observations.next() },
        fallbackLossMarker: { fallback.record($0) }
    )
    buffer.record(.init(component: .containment, event: .containmentStarted))
    buffer.record(.init(component: .containment, event: .containmentTerminal, disposition: .failed))
    await buffer.flush()

    #expect(fallback.markers.isEmpty)
    #expect(try await outbox.containmentDiscardMarkers().isEmpty)
    let reopened = try EndpointLogStreamOutbox(location: location, signingKey: ContainmentTestKey())
    let batch = try #require(await reopened.pendingBatch(now: 2))
    #expect(batch.firstSequence == 1)
    #expect(batch.lastSequence == 2)
    #expect(batch.lossIntervals.isEmpty)
}

@Test("inactive containment streaming checks policy once per observation window")
func containmentInactiveStreamDoesNotRetry() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: S_IRWXU]
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let attempts = LockedContainmentClock([1, 2, 3, 4, 5, 6, 7])
    let observations = LockedContainmentClock([1, 250_000_002])
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: try EndpointLogStreamOutbox.makeRecorder(
            location: directory.appendingPathComponent("outbox.json"),
            now: { attempts.next() },
            unixNanoseconds: { 44 }
        ),
        retryPolicy: .testing(
            maximumAttempts: 3,
            wallClockBudget: .seconds(5),
            attemptTimeout: .seconds(1)
        ),
        unixNanoseconds: { observations.next() },
        fallbackLossMarker: { fallback.record($0) }
    )
    buffer.record(containmentRecord("start"))
    buffer.record(containmentRecord("finish"))

    await buffer.flush()

    #expect(fallback.markers.map(\.recordCount) == [1, 1])
    #expect(attempts.next() == 3)
}

@Test("inactive endpoint streaming emits the independent local structured marker")
func containmentInactiveConfigurationUsesFallbackMarker() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: S_IRWXU]
    )
    let location = directory.appendingPathComponent("outbox.json")
    let outbox = try EndpointLogStreamOutbox(
        location: location,
        signingKey: ContainmentTestKey()
    )
    try await outbox.apply(
        configuration: .init(
            state: .enabled,
            issuedAt: 1,
            expiresAt: 2,
            retentionClass: .diagnostic
        ),
        now: 1
    )
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: await outbox.makeRecorder(now: { 2 }, unixNanoseconds: { 44 }),
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .milliseconds(50)),
        unixNanoseconds: { 44 },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("one"))

    await buffer.flush()

    let marker = try #require(fallback.markers.first)
    #expect(fallback.markers.count == 1)
    #expect(marker.recordCount == 1)
    #expect(marker.firstObservedAtUnixNanoseconds == 44)
    #expect(marker.lastObservedAtUnixNanoseconds == 44)
    #expect(try await outbox.containmentDiscardMarkers().isEmpty)
}

@Test("unavailable recorder emits the independent local structured marker")
func containmentUnavailableRecorderUsesFallbackMarker() async throws {
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: nil,
        unixNanoseconds: { 33 },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("one"))

    await buffer.flush()

    let marker = try #require(fallback.markers.first)
    #expect(fallback.markers.count == 1)
    #expect(marker.recordCount == 1)
    #expect(marker.firstObservedAtUnixNanoseconds == 33)
    #expect(marker.lastObservedAtUnixNanoseconds == 33)
}

@Test("timeout before marker admission makes a best-effort structured marker attempt")
func containmentTimeoutBeforeMarkerAdmissionAttemptsFallbackMarker() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: S_IRWXU]
    )
    let location = directory.appendingPathComponent("outbox.json")
    let boundary = BlockingContainmentWriteBoundary(blockingWriteOrdinal: 2)
    let outbox = try EndpointLogStreamOutbox(
        location: location,
        signingKey: ContainmentTestKey(),
        fileOperations: boundary.operations
    )
    try await outbox.apply(
        configuration: .init(
            state: .enabled,
            issuedAt: 1,
            expiresAt: 1_000,
            retentionClass: .diagnostic
        ),
        now: 1
    )
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: await outbox.makeRecorder(now: { 1 }, unixNanoseconds: { 66 }),
        retryPolicy: .testing(
            maximumAttempts: 1,
            wallClockBudget: .milliseconds(50),
            attemptTimeout: .milliseconds(35)
        ),
        unixNanoseconds: { 66 },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("one"))
    let flushTask = Task { await buffer.flush() }
    defer { boundary.release() }
    try await boundary.waitUntilBlocked()

    await flushTask.value
    boundary.release()

    let marker = try #require(fallback.markers.first)
    #expect(fallback.markers.count == 1)
    #expect(marker.recordCount == 1)
    #expect(marker.firstObservedAtUnixNanoseconds == 66)
    #expect(marker.lastObservedAtUnixNanoseconds == 66)
}

@Test("slow production durability leaves an attributable range and attempts a best-effort marker")
func containmentSlowProductionBoundaryLeavesDetectableGap() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: S_IRWXU]
    )
    let location = directory.appendingPathComponent("outbox.json")
    let boundary = BlockingContainmentWriteBoundary(blockingWriteOrdinal: 3)
    let outbox = try EndpointLogStreamOutbox(
        location: location,
        signingKey: ContainmentTestKey(),
        fileOperations: boundary.operations
    )
    try await outbox.apply(
        configuration: .init(
            state: .enabled,
            issuedAt: 1,
            expiresAt: 1_000,
            retentionClass: .diagnostic
        ),
        now: 1
    )
    let fallback = CapturingFallbackLossMarker()
    // The attempt must still be in flight when the boundary blocks the third
    // synchronous write, so the timeout has to outlast the two real writes that
    // precede it. A loaded CI runner has taken longer than 75 ms for those two,
    // which made the attempt give up before the boundary ever saw ordinal 3.
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: await outbox.makeRecorder(now: { 1 }, unixNanoseconds: { 77 }),
        retryPolicy: .testing(
            maximumAttempts: 1,
            wallClockBudget: .seconds(2),
            attemptTimeout: .milliseconds(750)
        ),
        unixNanoseconds: { 77 },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("one"))
    let flushTask = Task { await buffer.flush() }
    defer { boundary.release() }
    try await boundary.waitUntilBlocked(timeout: .seconds(5))

    await flushTask.value

    let state = try #require(
        JSONSerialization.jsonObject(with: Data(contentsOf: location)) as? [String: Any]
    )
    let operations = try #require(state["containmentOperations"] as? [[String: Any]])
    #expect(operations.count == 1)
    #expect(operations.first?["representation"] as? String == "loss")
    #expect((operations.first?["recordCount"] as? NSNumber)?.uint64Value == 1)
    #expect((operations.first?["firstObservedAtUnixNanoseconds"] as? NSNumber)?.uint64Value == 77)
    #expect((operations.first?["lastObservedAtUnixNanoseconds"] as? NSNumber)?.uint64Value == 77)
    let fallbackMarker = try #require(fallback.markers.first)
    #expect(fallback.markers.count == 1)
    #expect(fallbackMarker.recordCount == 1)
    #expect(fallbackMarker.firstObservedAtUnixNanoseconds == 77)
    #expect(fallbackMarker.lastObservedAtUnixNanoseconds == 77)

    boundary.release()
    try await Task.sleep(for: .milliseconds(50))
    #expect(try await outbox.retainedRecordCount() == 1)
    #expect(try await outbox.losses().isEmpty)
}

@Test("same-severity overflow is split into exact non-overlapping observation windows")
func containmentSameSeverityOverflowUsesBoundedWindows() async {
    let recorder = TransactionRecorder()
    let times = LockedContainmentClock(
        [1, 2, 250_000_003] + Array(repeating: 250_000_003, count: 16)
    )
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        unixNanoseconds: { times.next() }
    )
    buffer.record(containmentRecord("retained"))
    buffer.record(containmentRecord("early-overflow"))
    buffer.record(containmentRecord("late-overflow"))

    await buffer.flush()
    await buffer.flush()

    let operations = await recorder.operations
    #expect(operations.count == 2)
    let first = operations.first
    let second = operations.dropFirst().first
    #expect(first?.records.map(\.digest) == ["retained"])
    #expect(first?.losses.map(\.count) == [1])
    #expect(second?.records.isEmpty == true)
    #expect(second?.losses.map(\.count) == [1])
    #expect(operations.allSatisfy {
        $0.lastObservedAtUnixNanoseconds - $0.firstObservedAtUnixNanoseconds
            <= 250_000_000
    })
}

@Test("overflow metadata pressure emits exact bounded windows")
func containmentOverflowMetadataIsFinitelyBounded() async throws {
    let recorder = TransactionRecorder()
    let fallback = CapturingFallbackLossMarker()
    let overflowCount = 12
    let times = LockedContainmentClock(
        [0] + (1...overflowCount).map { UInt64($0) * 250_000_001 }
    )
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        unixNanoseconds: { times.next() },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("retained"))
    for index in 0..<overflowCount {
        buffer.record(containmentRecord("overflow-\(index)"))
    }

    await buffer.flush()

    let operations = await recorder.operations
    #expect(operations.count == 9)
    let persistedLossCount = operations.flatMap(\.losses).reduce(0) { $0 + Int($1.count) }
    let fallbackLossCount = fallback.markers.reduce(0) { $0 + Int($1.recordCount) }
    #expect(persistedLossCount + fallbackLossCount == overflowCount)
    #expect(fallback.markers.count == 4)
    #expect(fallback.markers.allSatisfy { marker in
        marker.lastObservedAtUnixNanoseconds - marker.firstObservedAtUnixNanoseconds
            <= 250_000_000
    })
    #expect(fallback.markers.map(\.firstObservedAtUnixNanoseconds) == [
        250_000_001,
        500_000_002,
        750_000_003,
        1_000_000_004
    ])
    let finalOperation = try #require(operations.last)
    #expect(finalOperation.firstObservedAtUnixNanoseconds == 3_000_000_012)
    #expect(finalOperation.lastObservedAtUnixNanoseconds == 3_000_000_012)
}

@Test("a representable loss count rolls over before it can saturate")
func containmentRepresentableLossCountRolloverIsExplicit() async throws {
    let recorder = TransactionRecorder()
    let fallback = CapturingFallbackLossMarker()
    let times = LockedContainmentClock([10, 11, 12, 13])
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        maximumRepresentableLossCount: 2,
        unixNanoseconds: { times.next() },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("retained"))
    buffer.record(containmentRecord("loss-one"))
    buffer.record(containmentRecord("loss-two"))
    buffer.record(containmentRecord("loss-three"))

    await buffer.flush()

    let operation = try #require(await recorder.operations.first)
    #expect(operation.losses.map(\.count) == [1])
    let marker = try #require(fallback.markers.first)
    #expect(marker.recordCount == 2)
    #expect(marker.firstObservedAtUnixNanoseconds == 11)
    #expect(marker.lastObservedAtUnixNanoseconds == 12)
}

@Test("an observation window ending near UInt64.max saturates without wrapping")
func containmentObservationWindowNearUInt64MaximumDoesNotOverflow() async throws {
    let recorder = TransactionRecorder()
    let times = LockedContainmentClock([UInt64.max - 100, UInt64.max])
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        unixNanoseconds: { times.next() }
    )
    buffer.record(containmentRecord("retained"))
    buffer.record(containmentRecord("overflow"))

    await buffer.flush()

    let operation = try #require(await recorder.operations.first)
    #expect(operation.records.map(\.digest) == ["retained"])
    #expect(operation.losses.map(\.count) == [1])
    #expect(operation.firstObservedAtUnixNanoseconds == UInt64.max - 100)
    #expect(operation.lastObservedAtUnixNanoseconds == UInt64.max)
}

@Test("reversed overflow arrivals never move an interval end backward")
func containmentOverflowIntervalEndIsMonotonic() async throws {
    let recorder = TransactionRecorder()
    let times = LockedContainmentClock([100, 200, 250, 225])
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        unixNanoseconds: { times.next() }
    )
    buffer.record(containmentRecord("retained"))
    buffer.record(containmentRecord("overflow-first"))
    buffer.record(containmentRecord("overflow-later"))
    buffer.record(containmentRecord("overflow-reversed"))

    await buffer.flush()

    let operation = try #require(await recorder.operations.first)
    #expect(operation.losses.map(\.count) == [3])
    #expect(operation.firstObservedAtUnixNanoseconds == 100)
    #expect(operation.lastObservedAtUnixNanoseconds == 250)
}

@Test("one containment flush persists every observation window including its terminal record")
func containmentFlushesEveryObservationWindow() async {
    let recorder = TransactionRecorder()
    let times = LockedContainmentClock([1, 250_000_002])
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 2,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        unixNanoseconds: { times.next() }
    )
    buffer.record(containmentRecord("started"))
    buffer.record(containmentRecord("terminal"))

    await buffer.flush()

    let operations = await recorder.operations
    #expect(operations.count == 2)
    #expect(operations.flatMap(\.records).map(\.digest) == ["started", "terminal"])
    #expect(operations.map(\.firstObservedAtUnixNanoseconds) == [1, 250_000_002])
    #expect(operations.map(\.lastObservedAtUnixNanoseconds) == [1, 250_000_002])
}

@Test("one containment flush shares its deadline across every selected observation window")
func containmentFlushSharesDeadlineAcrossObservationWindows() async {
    let recorder = DelayedTransactionRecorder(delay: .milliseconds(90))
    let windowCount = 200
    let times = LockedContainmentClock(
        (0..<windowCount).map { UInt64($0) * 250_000_001 + 1 }
    )
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: windowCount,
        retryPolicy: .testing(
            maximumAttempts: 1,
            wallClockBudget: .seconds(2),
            attemptTimeout: .seconds(1)
        ),
        unixNanoseconds: { times.next() }
    )
    for index in 0..<windowCount {
        buffer.record(containmentRecord("window-\(index)"))
    }
    let clock = ContinuousClock()
    let started = clock.now

    await buffer.flush()

    #expect(started.duration(to: clock.now) < .seconds(10))
    #expect(await recorder.attempts < windowCount)
}

@Test("a cutoff cannot skip an overflow window extended while flush selection starts")
func containmentCutoffSelectsAgainstConcurrentOverflowAtomically() async {
    var skippedSelectedWindow = false

    for _ in 0..<100 {
        let recorder = TransactionRecorder()
        let times = LockedContainmentClock([1, 2, 3])
        let buffer = ContainmentEndpointLogBuffer(
            base: BrewMDMDiscardingEndpointLogger(),
            recorder: recorder,
            capacity: 1,
            retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
            unixNanoseconds: { times.next() }
        )
        buffer.record(containmentRecord("retained"))
        buffer.record(containmentRecord("selected-overflow"))

        await withTaskGroup(of: Void.self) { group in
            group.addTask { await buffer.flush() }
            group.addTask { buffer.record(containmentRecord("concurrent-overflow")) }
        }

        let firstOperation = await recorder.operations.first
        if firstOperation?.losses.isEmpty == true {
            skippedSelectedWindow = true
            break
        }
    }

    #expect(!skippedSelectedWindow)
}

@Test("a selected loss window is detached before later overflow can change its interval")
func containmentSelectedLossWindowIsImmutable() async throws {
    let recorder = SlowTransactionRecorder()
    let fallback = CapturingFallbackLossMarker()
    let times = LockedContainmentClock([1, 2, 3, 4])
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        unixNanoseconds: { times.next() },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("retained"))
    buffer.record(containmentRecord("selected-overflow"))

    let firstFlush = Task { await buffer.flush() }
    await recorder.waitUntilFirstAttempt()
    buffer.record(containmentRecord("queued-after-selection"))
    buffer.record(containmentRecord("later-overflow"))
    await recorder.releaseFirstAttempt()
    await firstFlush.value
    await buffer.flush()

    let operations = await recorder.operations
    #expect(operations.count == 1)
    #expect(operations[0].losses.map(\.count) == [1])
    #expect(operations[0].firstObservedAtUnixNanoseconds == 1)
    #expect(operations[0].lastObservedAtUnixNanoseconds == 2)
    let marker = try #require(fallback.markers.first)
    #expect(fallback.markers.count == 1)
    #expect(marker.recordCount == 2)
    #expect(marker.firstObservedAtUnixNanoseconds == 3)
    #expect(marker.lastObservedAtUnixNanoseconds == 4)
}

@Test("in-flight overflow is attributed before a one-shot flush returns")
func containmentInFlightOverflowIsAttributedBeforeReturn() async throws {
    let recorder = SlowTransactionRecorder()
    let fallback = CapturingFallbackLossMarker()
    let times = LockedContainmentClock([1, 2, 3, 4])
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .seconds(1)),
        unixNanoseconds: { times.next() },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRecord("retained"))
    buffer.record(containmentRecord("selected-overflow"))

    let flushing = Task { await buffer.flush() }
    await recorder.waitUntilFirstAttempt()
    buffer.record(containmentRecord("in-flight-record"))
    buffer.record(containmentRecord("in-flight-overflow"))
    await recorder.releaseFirstAttempt()
    await flushing.value

    let operations = await recorder.operations
    #expect(operations.count == 1)
    #expect(operations[0].records.map(\.digest) == ["retained"])
    #expect(operations[0].losses.map(\.count) == [1])
    let marker = try #require(fallback.markers.first)
    #expect(fallback.markers.count == 1)
    #expect(marker.recordCount == 2)
    #expect(marker.firstObservedAtUnixNanoseconds == 3)
    #expect(marker.lastObservedAtUnixNanoseconds == 4)
}

@Test("production commit exhaustion leaves the complete structured loss marker")
func containmentProductionRetryExhaustionLeavesMarker() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: S_IRWXU]
    )
    let location = directory.appendingPathComponent("outbox.json")
    let boundary = FailingContainmentCommitBoundary(firstFailingWrite: 3)
    let outbox = try EndpointLogStreamOutbox(
        location: location,
        signingKey: ContainmentTestKey(),
        fileOperations: boundary.operations
    )
    try await outbox.apply(
        configuration: .init(
            state: .enabled,
            issuedAt: 1,
            expiresAt: 1_000,
            retentionClass: .diagnostic
        ),
        now: 1
    )
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: await outbox.makeRecorder(now: { 1 }, unixNanoseconds: { 55 }),
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 3, wallClockBudget: .milliseconds(200)),
        unixNanoseconds: { 55 }
    )
    buffer.record(containmentRecord("one"))
    buffer.record(containmentRecord("two"))

    await buffer.flush()

    let marker = try #require(await outbox.containmentDiscardMarkers().first)
    #expect(marker.recordCount == 2)
    #expect(marker.firstObservedAtUnixNanoseconds == 55)
    #expect(marker.lastObservedAtUnixNanoseconds == 55)
    #expect(try await outbox.retainedRecordCount() == 0)
    let losses = try await outbox.losses()
    #expect(losses.count == 1)
    #expect(losses.first?.firstSequence == "1")
    #expect(losses.first?.lastSequence == "2")
}

private func containmentRecord(_ identifier: String) -> BrewMDMEndpointLogRecord {
    .init(component: .containment, event: .containmentStarted, digest: identifier)
}

// This scheduling double omits the production outbox's fsync, marker-first
// persistence and sequence-reservation rules; it only observes retry identity.
private actor TransactionRecorder: EndpointLogStreamRecording {
    private let failuresBeforeSuccess: Int
    private(set) var attempts = 0
    private(set) var operations: [ContainmentEndpointLogOperation] = []
    private(set) var marker: ContainmentEndpointLogDiscardMarker?

    init(failuresBeforeSuccess: Int = 0) {
        self.failuresBeforeSuccess = failuresBeforeSuccess
    }

    func recordContainment(_ operation: ContainmentEndpointLogOperation) throws {
        attempts += 1
        operations.append(operation)
        marker = operation.discardMarker
        if attempts <= failuresBeforeSuccess { throw EndpointLogStreamError.persistence }
        marker = nil
    }

    func record(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) throws {}
}

// This scheduling double omits production persistence and models only a
// non-returning recorder call at the bounded wait boundary.
/// Forwards to the real recorder and releases the test's shared-store lock
/// only once that recorder has been refused the given number of times.
private actor UnlockAfterRefusalsRecorder: EndpointLogStreamRecording {
    private let base: any EndpointLogStreamRecording
    private let descriptor: Int32
    private let refusalsBeforeUnlock: Int
    private(set) var refusals = 0

    init(base: any EndpointLogStreamRecording, descriptor: Int32, refusalsBeforeUnlock: Int) {
        self.base = base
        self.descriptor = descriptor
        self.refusalsBeforeUnlock = refusalsBeforeUnlock
    }

    func record(_ source: BrewMDMEndpointLogRecord) async throws {
        try await base.record(source)
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord) async throws {
        try await base.recordLoss(source)
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) async throws {
        try await base.recordLoss(source, count: count)
    }

    func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws {
        do {
            try await base.recordContainment(operation)
        } catch {
            refusals += 1
            if refusals == refusalsBeforeUnlock { _ = flock(descriptor, LOCK_UN) }
            throw error
        }
    }

    func recordContainment(
        _ operation: ContainmentEndpointLogOperation,
        markerInstalled: @escaping @Sendable () -> Void
    ) async throws {
        try await base.recordContainment(operation, markerInstalled: markerInstalled)
    }
}

private actor NeverReturningTransactionRecorder: EndpointLogStreamRecording {
    private(set) var marker: ContainmentEndpointLogDiscardMarker?
    private var continuation: CheckedContinuation<Void, Never>?

    func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws {
        marker = operation.discardMarker
        await withCheckedContinuation { continuation = $0 }
    }

    func release() { continuation?.resume(); continuation = nil }
    func record(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) throws {}
}

private actor DelayedTransactionRecorder: EndpointLogStreamRecording {
    let delay: Duration
    private(set) var attempts = 0

    init(delay: Duration) { self.delay = delay }

    func recordContainment(_: ContainmentEndpointLogOperation) async throws {
        attempts += 1
        try await Task.sleep(for: delay)
    }

    func record(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) throws {}
}

// This scheduling double omits production persistence and observes only
// bounded in-memory admission and operation ordering.
private actor SlowTransactionRecorder: EndpointLogStreamRecording {
    private(set) var operations: [ContainmentEndpointLogOperation] = []
    private var firstArrived = false
    private var firstReleased = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws {
        operations.append(operation)
        if !firstArrived {
            firstArrived = true
            let waiters = arrivalWaiters
            arrivalWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if !firstReleased {
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
        }
    }

    func waitUntilFirstAttempt() async {
        guard !firstArrived else { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func releaseFirstAttempt() {
        firstReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func record(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) throws {}
}

private func persistentRecorder() async throws -> (
    EndpointLogStreamOutbox,
    any EndpointLogStreamRecording,
    URL
) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: S_IRWXU]
    )
    let location = directory.appendingPathComponent("outbox.json")
    let outbox = try EndpointLogStreamOutbox(location: location, signingKey: ContainmentTestKey())
    try await outbox.apply(
        configuration: .init(
            state: .enabled,
            issuedAt: 1,
            expiresAt: 1_000,
            retentionClass: .diagnostic
        ),
        now: 1
    )
    return (outbox, await outbox.makeRecorder(now: { 1 }, unixNanoseconds: { 1 }), location)
}

private final class ContainmentTestKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()
    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
    func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

private final class CapturingFallbackLossMarker: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [ContainmentEndpointLogDiscardMarker] = []

    var markers: [ContainmentEndpointLogDiscardMarker] { lock.withLock { captured } }

    func record(_ marker: ContainmentEndpointLogDiscardMarker) {
        lock.withLock { captured.append(marker) }
    }
}

private final class LockedContainmentClock: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64]

    init(_ values: [UInt64]) { self.values = values }

    func next() -> UInt64 {
        lock.withLock {
            precondition(!values.isEmpty)
            return values.removeFirst()
        }
    }
}

private final class FailingContainmentCommitBoundary: @unchecked Sendable {
    private let lock = NSLock()
    private let firstFailingWrite: Int
    private var writeCount = 0

    init(firstFailingWrite: Int) {
        self.firstFailingWrite = firstFailingWrite
    }

    var operations: EndpointLogStreamFileOperations {
        .init(
            write: { [self] data, descriptor in
                let shouldFail = lock.withLock {
                    writeCount += 1
                    return writeCount >= firstFailingWrite
                }
                if shouldFail { throw EndpointLogStreamError.persistence }
                try writeContainmentTestData(data, to: descriptor)
            },
            rename: { renameat($0, $1, $2, $3) },
            lock: { flock($0, LOCK_EX | LOCK_NB) },
            fsync: { Darwin.fsync($0) }
        )
    }
}

func writeContainmentTestData(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { raw in
        guard let baseAddress = raw.baseAddress else { throw EndpointLogStreamError.persistence }
        var offset = 0
        while offset < raw.count {
            let count = Darwin.write(
                descriptor,
                baseAddress.advanced(by: offset),
                raw.count - offset
            )
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw EndpointLogStreamError.persistence }
            offset += count
        }
    }
}
