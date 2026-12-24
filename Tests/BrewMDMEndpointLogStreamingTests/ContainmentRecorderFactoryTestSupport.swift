import BrewMDMLogging
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEndpointLogStreaming

// A suspended attempt can only time out after the test has observed its
// boundary. Ordinary attempts cancel their own separate timer on return.
final class ContainmentTestClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)

    var now: ContinuousClock.Instant { instant.withLock { $0 } }

    func advance(by delay: Duration) {
        instant.withLock { $0 += delay }
    }

    func expire(at deadline: ContinuousClock.Instant) {
        instant.withLock { $0 = deadline }
    }
}

extension ContainmentEndpointLogRetryPolicy {
    static func controlled(
        maximumAttempts: Int,
        wallClockBudget: Duration,
        attemptTimeout: Duration = .milliseconds(75),
        clock: ContainmentTestClock = ContainmentTestClock(),
        expireAfter: (@Sendable () async -> Void)? = nil
    ) -> Self {
        var policy = Self.testing(
            maximumAttempts: maximumAttempts,
            wallClockBudget: wallClockBudget,
            attemptTimeout: attemptTimeout,
            retryDelay: .zero
        )
        policy.now = { clock.now }
        policy.waitUntil = { deadline in
            if let expireAfter {
                await expireAfter()
                if !Task.isCancelled { clock.expire(at: deadline) }
            } else {
                let timer = AsyncStream<Void>.makeStream()
                defer { timer.continuation.finish() }
                for await _ in timer.stream {}
            }
        }
        return policy
    }
}

final class RecorderFactoryAttemptSignal: Sendable {
    private let recordedAttempts = Mutex(0)
    private let recordedFailures = Mutex(0)

    var attempts: Int { recordedAttempts.withLock { $0 } }
    var failures: Int { recordedFailures.withLock { $0 } }

    func recordAttempt() {
        recordedAttempts.withLock { $0 += 1 }
    }

    func recordFailure() {
        recordedFailures.withLock { $0 += 1 }
    }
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

final class BlockedRecorderFactory: Sendable {
    private let entered = AsyncStream<Void>.makeStream()
    private let release = DispatchSemaphore(value: 0)
    private let recordedAttempts = Mutex(0)

    var attempts: Int { recordedAttempts.withLock { $0 } }

    func makeRecorder() throws -> any EndpointLogStreamRecording {
        recordedAttempts.withLock { $0 += 1 }
        entered.continuation.finish()
        release.wait()
        throw EndpointLogStreamError.persistence
    }

    func waitUntilEntered() async {
        for await _ in entered.stream {}
    }

    func unblock() { release.signal() }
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

// This double models a suspended transaction without writing to an outbox.
actor NeverReturningTransactionRecorder: EndpointLogStreamRecording {
    private(set) var marker: ContainmentEndpointLogDiscardMarker?
    private var continuation: CheckedContinuation<Void, Never>?
    private let entered = AsyncStream<Void>.makeStream()

    func waitUntilEntered() async {
        for await _ in entered.stream {}
    }

    func recordContainment(_ operation: ContainmentEndpointLogOperation) async throws {
        marker = operation.discardMarker
        await withCheckedContinuation {
            continuation = $0
            entered.continuation.finish()
        }
    }

    func release() { continuation?.resume(); continuation = nil }
    func record(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) throws {}
}

actor DelayedTransactionRecorder: EndpointLogStreamRecording {
    let clock: ContainmentTestClock
    let delay: Duration
    private(set) var attempts = 0

    init(clock: ContainmentTestClock, delay: Duration) {
        self.clock = clock
        self.delay = delay
    }

    func recordContainment(_: ContainmentEndpointLogOperation) async throws {
        attempts += 1
        clock.advance(by: delay)
    }

    func record(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord) throws {}
    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) throws {}
}
