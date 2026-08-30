import Foundation

@testable import BrewMDMEndpointLogStreaming

// Give the test task time to release the real lock after it observes the first
// factory failure; production's 10 ms delay made that test scheduler-dependent.
let containmentLockContentionRetryPolicy = ContainmentEndpointLogRetryPolicy.testing(
    maximumAttempts: 3,
    wallClockBudget: .seconds(5),
    attemptTimeout: .seconds(1),
    retryDelay: .seconds(1)
)

final class RecorderFactoryAttemptSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedAttempts = 0
    private var recordedFailures = 0

    var attempts: Int { lock.withLock { recordedAttempts } }
    var failures: Int { lock.withLock { recordedFailures } }

    func recordAttempt() {
        lock.withLock { recordedAttempts += 1 }
    }

    func recordFailure() {
        lock.withLock { recordedFailures += 1 }
    }

    func waitUntilFirstFailure() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while failures == 0 {
            guard clock.now < deadline else {
                throw RecorderFactoryAttemptWaitError.deadlineExceeded
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func waitUntilAttempts(atLeast count: Int) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while attempts < count {
            guard clock.now < deadline else {
                throw RecorderFactoryAttemptWaitError.deadlineExceeded
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private enum RecorderFactoryAttemptWaitError: Error {
    case deadlineExceeded
}

final class FailingRecorderFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedAttempts = 0

    var attempts: Int { lock.withLock { recordedAttempts } }

    func makeRecorder() throws -> any EndpointLogStreamRecording {
        lock.withLock { recordedAttempts += 1 }
        throw EndpointLogStreamError.persistence
    }
}

final class DelayedFailingRecorderFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let delay: DispatchTimeInterval
    private var recordedAttempts = 0

    init(delay: DispatchTimeInterval) { self.delay = delay }

    var attempts: Int { lock.withLock { recordedAttempts } }

    func makeRecorder() throws -> any EndpointLogStreamRecording {
        lock.withLock { recordedAttempts += 1 }
        _ = DispatchSemaphore(value: 0).wait(timeout: .now() + delay)
        throw EndpointLogStreamError.persistence
    }
}
