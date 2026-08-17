import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import Foundation
import Testing

@Test("containment admission stays bounded and preserves overflow cardinality")
func containmentAdmissionIsBounded() async {
    let recorder = CapturingEndpointLogStreamRecorder()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: recorder,
        capacity: 2
    )

    for _ in 0..<5 {
        buffer.record(.init(component: .containment, event: .containmentStarted))
    }
    await buffer.flush()

    let snapshot = await recorder.snapshot()
    #expect(snapshot.records == 2)
    #expect(snapshot.losses == [3])
}

@Test("containment recorder failure is pre-admission best effort and never blocks primary logging")
func containmentRecorderFailureRemainsOutOfBand() async {
    let base = CapturingContainmentLogger()
    let recorder = FailingContainmentRecorder()
    let buffer = ContainmentEndpointLogBuffer(base: base, recorder: recorder)

    buffer.record(.init(component: .containment, event: .containmentStarted))
    await buffer.flush()
    await buffer.flush()

    #expect(base.count == 1)
    #expect(await recorder.attempts == 1)
}

private actor CapturingEndpointLogStreamRecorder: EndpointLogStreamRecording {
    private var records = 0
    private var losses: [UInt64] = []

    func record(_ source: BrewMDMEndpointLogRecord) {
        records += 1
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord) {
        losses.append(1)
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) {
        losses.append(count)
    }

    func snapshot() -> (records: Int, losses: [UInt64]) {
        (records, losses)
    }
}

private final class CapturingContainmentLogger: BrewMDMEndpointLogging, @unchecked Sendable {
    private let lock = NSLock()
    private var records = 0

    var count: Int { lock.withLock { records } }

    func record(_ record: BrewMDMEndpointLogRecord) {
        lock.withLock { records += 1 }
    }
}

private actor FailingContainmentRecorder: EndpointLogStreamRecording {
    private(set) var attempts = 0

    func record(_ source: BrewMDMEndpointLogRecord) throws {
        attempts += 1
        throw EndpointLogStreamError.persistence
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord) throws {
        attempts += 1
        throw EndpointLogStreamError.persistence
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) throws {
        attempts += 1
        throw EndpointLogStreamError.persistence
    }
}
