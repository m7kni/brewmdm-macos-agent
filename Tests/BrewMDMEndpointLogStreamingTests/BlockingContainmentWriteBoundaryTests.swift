import BrewMDMEndpointLogStreaming
import Darwin
import Dispatch
import Foundation
import Testing

@Test("blocked containment write diagnostics report the observed synchronous write count")
func containmentBlockedWriteDiagnosticReportsObservedWriteCount() async {
    let boundary = BlockingContainmentWriteBoundary(blockingWriteOrdinal: 3)
    let clock = ContinuousClock()
    let started = clock.now

    do {
        try await boundary.waitUntilBlocked(timeout: .milliseconds(20))
        #expect(Bool(false))
    } catch {
        #expect(started.duration(to: clock.now) < .seconds(1))
        #expect(
            String(describing: error)
                == "timed out waiting for synchronous write ordinal 3; observed synchronous write count: 0"
        )
    }
}

final class BlockingContainmentWriteBoundary: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private let blockingWriteOrdinal: Int
    private var writeCount = 0
    private var blocked = false
    private var released = false

    init(blockingWriteOrdinal: Int) {
        self.blockingWriteOrdinal = blockingWriteOrdinal
    }

    var operations: EndpointLogStreamFileOperations {
        .init(
            write: { [self] data, descriptor in
                try writeContainmentTestData(data, to: descriptor)
                let shouldBlock = lock.withLock {
                    writeCount += 1
                    if writeCount == blockingWriteOrdinal {
                        blocked = true
                        return !released
                    }
                    return false
                }
                if shouldBlock { semaphore.wait() }
            },
            rename: { renameat($0, $1, $2, $3) },
            lock: { flock($0, LOCK_EX | LOCK_NB) },
            // The injected write is the boundary under test. A real fsync here
            // makes reaching the next write depend on unrelated runner I/O.
            fsync: { _ in 0 }
        )
    }

    func waitUntilBlocked(timeout: Duration = .seconds(1)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)

        while true {
            let state = lock.withLock { (blocked, writeCount) }
            if state.0 { return }
            guard clock.now < deadline else {
                throw BlockingContainmentWriteBoundaryWaitError.timedOut(
                    waitingForWriteOrdinal: blockingWriteOrdinal,
                    observedWriteCount: state.1
                )
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func release() {
        let shouldSignal = lock.withLock {
            guard !released else { return false }
            released = true
            return blocked
        }
        if shouldSignal { semaphore.signal() }
    }
}

private enum BlockingContainmentWriteBoundaryWaitError: Error, CustomStringConvertible {
    case timedOut(waitingForWriteOrdinal: Int, observedWriteCount: Int)

    var description: String {
        switch self {
        case let .timedOut(waitingForWriteOrdinal, observedWriteCount):
            "timed out waiting for synchronous write ordinal \(waitingForWriteOrdinal); "
                + "observed synchronous write count: \(observedWriteCount)"
        }
    }
}
