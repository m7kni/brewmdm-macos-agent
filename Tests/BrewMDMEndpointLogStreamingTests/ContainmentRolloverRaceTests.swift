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
    DispatchQueue.global().async {
        buffer.record(containmentRaceRecord("overflow-next"))
        recording.continuation.finish()
    }
    await fallback.waitUntilInvoked()

    let started = clock.now
    let flushing = Task { await buffer.flush() }
    await flushing.value
    #expect(started.duration(to: clock.now) == .zero)
    let operations = await recorder.operations
    fallback.release()
    for await _ in recording.stream {}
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
    private var captured: [ContainmentEndpointLogDiscardMarker] = []
    private let invoked = AsyncStream<Void>.makeStream()

    var markers: [ContainmentEndpointLogDiscardMarker] { lock.withLock { captured } }

    func record(_ marker: ContainmentEndpointLogDiscardMarker) {
        lock.withLock {
            captured.append(marker)
            invoked.continuation.finish()
        }
        released.wait()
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
