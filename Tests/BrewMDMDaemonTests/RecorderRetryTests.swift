import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemonExecutable

@Test("Recorder retries cap, recover on durable progress and log only transitions", .timeLimit(.minutes(1)))
func recorderRetryTransitions() async throws {
    let delays = Mutex<[Duration]>([])
    let transitions = Mutex<[Bool]>([])
    let (finished, signal) = AsyncStream<Void>.makeStream()
    let cell = BrewMDMEndpointLogStreamRecorderCell(
        admissionCapacity: 1,
        sleep: { delay in delays.withLock { $0.append(delay) } },
        healthChanged: { blocked in
            let done = transitions.withLock {
                $0.append(blocked)
                return $0.count == 4
            }
            if done { signal.finish() }
        })
    cell.admit(.init(component: .daemon, event: .daemonStarted))
    cell.admit(.init(component: .daemon, event: .daemonStarted))
    let recorder = RecoveringRecorder()
    await cell.install(recorder)
    for await _ in finished {}
    #expect(transitions.withLock { $0 } == [true, false, true, false])
    let expected = [50, 100, 200, 400, 800, 1600, 3200, 6400, 12800, 25600, 30000, 30000, 50]
    #expect(delays.withLock { $0 } == expected.map { Duration.milliseconds($0) })
    #expect(await recorder.attempts == 13)
    #expect(await recorder.lossAttempts == 2)
}

private actor RecoveringRecorder: EndpointLogStreamRecording {
    var attempts = 0
    var lossAttempts = 0

    func record(_ source: BrewMDMEndpointLogRecord) throws {
        attempts += 1
        if attempts <= 12 { throw EndpointLogStreamError.persistence }
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord) throws {
        lossAttempts += 1
        if lossAttempts == 1 { throw EndpointLogStreamError.persistence }
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) throws {
        #expect(count == 1)
        try recordLoss(source)
    }
}
