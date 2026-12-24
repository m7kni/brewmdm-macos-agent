import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import BrewMDMProtocol
import Dispatch
import Foundation
import Testing

@Test(
    "a rollover marker starts before a concurrent flush returns within its deadline",
    .timeLimit(.minutes(1)), arguments: [false, true]
)
func containmentRolloverMarkerPrecedesBoundedConcurrentFlushReturn(failRecording: Bool) async throws {
    let recorder = ContainmentRaceRecorder(failRecording: failRecording)
    let fallback = BlockingFallbackLossMarker()
    let clock = ContainmentTestClock()
    let times = ContainmentRaceClock([1, 2, 3])
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .controlled(maximumAttempts: 1, wallClockBudget: .milliseconds(40), clock: clock),
        maximumRepresentableLossCount: 1,
        unixNanoseconds: { times.next() },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRaceRecord("retained"))
    buffer.record(containmentRaceRecord("overflow-full"))

    let recording = AsyncStream<Void>.makeStream()
    Thread.detachNewThread {
        buffer.record(containmentRaceRecord("overflow-next"))
        recording.continuation.finish()
    }
    await fallback.waitUntilInvoked()
    try Task.checkCancellation()

    let started = clock.now
    await buffer.flush()
    #expect(started.duration(to: clock.now) == .zero)
    let operations = await recorder.operations
    fallback.release()
    for await _ in recording.stream {}
    #expect(!fallback.timedOut)
    let operation = try #require(operations.first)
    #expect(operation.records.map(\.digest) == ["retained"])
    #expect(operation.losses.map(\.count) == [1])

    if failRecording {
        #expect(fallback.markers.map(\.recordCount) == [1, 2])
    } else {
        #expect(fallback.markers.map(\.recordCount) == [1])
    }
}

private func containmentRaceRecord(_ identifier: String) -> BrewMDMEndpointLogRecord {
    .init(component: .containment, event: .containmentStarted, digest: identifier)
}

private actor ContainmentRaceRecorder: EndpointLogStreamRecording {
    private(set) var operations: [ContainmentEndpointLogOperation] = []

    private let failRecording: Bool

    init(failRecording: Bool) { self.failRecording = failRecording }

    func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws {
        operations.append(operation)
        if failRecording { throw EndpointLogStreamError.persistence }
    }

    func record(_: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_: BrewMDMEndpointLogRecord, count _: UInt64) throws {}
}

private final class BlockingFallbackLossMarker: @unchecked Sendable {
    private let lock = NSLock()
    private let released = DispatchSemaphore(value: 0)
    private var releaseTimedOut = false
    private var captured: [ContainmentEndpointLogDiscardMarker] = []
    private let invoked = AsyncStream<Void>.makeStream()

    var timedOut: Bool { lock.withLock { releaseTimedOut } }
    var markers: [ContainmentEndpointLogDiscardMarker] { lock.withLock { captured } }

    func record(_ marker: ContainmentEndpointLogDiscardMarker) {
        // Only the rollover producer on its own thread waits. A flush that
        // reports another loss must be able to return and release it.
        let first = lock.withLock {
            captured.append(marker)
            return captured.count == 1
        }
        guard first else { return }
        invoked.continuation.finish()
        if released.wait(timeout: .now() + 30) == .timedOut {
            lock.withLock { releaseTimedOut = true }
        }
    }

    func waitUntilInvoked() async {
        for await _ in invoked.stream {}
    }

    func release() { released.signal() }
}

private final class ContainmentRaceClock: @unchecked Sendable {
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
