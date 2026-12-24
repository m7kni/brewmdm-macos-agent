import Darwin
import Foundation
import Testing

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

func constructionDeadlinePolicy(for factory: DelayedFailingRecorderFactory) -> ContainmentEndpointLogRetryPolicy {
    // Hold time at admission until construction starts. A late dispatch
    // otherwise correctly skips construction and exercises a different path.
    let start = ContinuousClock.now
    var policy = ContainmentEndpointLogRetryPolicy.testing(
        maximumAttempts: 1,
        wallClockBudget: .milliseconds(30),
        attemptTimeout: .milliseconds(20)
    )
    policy.now = { factory.attempts == 0 ? start : .now }
    policy.waitUntil = { deadline in
        #expect(deadline == start + .milliseconds(20))
        while factory.attempts == 0, ContinuousClock.now - start < .milliseconds(500) {
            await Task.yield()
        }
        try? await Task.sleep(until: deadline, clock: .continuous)
    }
    return policy
}
