import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import BrewMDMProtocol
import Dispatch
import Foundation
import Testing

@Test("a rollover marker starts before a concurrent flush returns within its deadline")
func containmentRolloverMarkerPrecedesBoundedConcurrentFlushReturn() async throws {
    let recorder = ContainmentRaceRecorder()
    let fallback = BlockingFallbackLossMarker()
    let times = ContainmentRaceClock([1, 2, 3])
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 1,
        retryPolicy: .testing(maximumAttempts: 1, wallClockBudget: .milliseconds(40)),
        maximumRepresentableLossCount: 1,
        unixNanoseconds: { times.next() },
        fallbackLossMarker: { marker in fallback.record(marker) }
    )
    buffer.record(containmentRaceRecord("retained"))
    buffer.record(containmentRaceRecord("overflow-full"))

    let recording = Task.detached {
        buffer.record(containmentRaceRecord("overflow-next"))
    }
    try await fallback.waitUntilInvoked()

    let clock = ContinuousClock()
    let started = clock.now
    let flushing = Task { await buffer.flush() }
    await flushing.value
    #expect(started.duration(to: clock.now) < .seconds(2))
    let operation = try #require(await recorder.operations.first)
    #expect(operation.records.map(\.digest) == ["retained"])
    #expect(operation.losses.map(\.count) == [1])

    fallback.release()
    await recording.value

    #expect(fallback.markers.map(\.recordCount) == [1])
}

private func containmentRaceRecord(_ identifier: String) -> BrewMDMEndpointLogRecord {
    .init(component: .containment, event: .containmentStarted, digest: identifier)
}

private actor ContainmentRaceRecorder: EndpointLogStreamRecording {
    private(set) var operations: [ContainmentEndpointLogOperation] = []

    func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws {
        operations.append(operation)
    }

    func record(_: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_: BrewMDMEndpointLogRecord, count _: UInt64) throws {}
}

private final class BlockingFallbackLossMarker: @unchecked Sendable {
    private let lock = NSLock()
    private let released = DispatchSemaphore(value: 0)
    private var captured: [ContainmentEndpointLogDiscardMarker] = []
    private var hasInvoked = false

    var markers: [ContainmentEndpointLogDiscardMarker] { lock.withLock { captured } }

    func record(_ marker: ContainmentEndpointLogDiscardMarker) {
        lock.withLock {
            captured.append(marker)
            hasInvoked = true
        }
        released.wait()
    }

    func waitUntilInvoked() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !lock.withLock({ hasInvoked }) {
            guard clock.now < deadline else {
                throw ContainmentRaceWaitError.deadlineExceeded
            }
            try await Task.sleep(for: .milliseconds(1))
        }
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

private enum ContainmentRaceWaitError: Error {
    case deadlineExceeded
}
