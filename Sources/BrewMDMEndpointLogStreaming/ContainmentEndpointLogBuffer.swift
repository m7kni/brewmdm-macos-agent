import BrewMDMBuild
import BrewMDMLogging
import BrewMDMProtocol
import Foundation
import OSLog

package struct ContainmentEndpointLogRetryPolicy: Sendable {
    package let maximumAttempts: Int
    package let wallClockBudget: Duration
    package let attemptTimeout: Duration
    package let retryDelay: Duration

    package static let production = Self(
        maximumAttempts: ContainmentEndpointLogBuffer.maximumFlushAttempts,
        wallClockBudget: ContainmentEndpointLogBuffer.maximumFlushDuration,
        attemptTimeout: .milliseconds(75),
        retryDelay: .milliseconds(10)
    )

    package static func testing(
        maximumAttempts: Int,
        wallClockBudget: Duration,
        attemptTimeout: Duration = .milliseconds(75),
        retryDelay: Duration = .milliseconds(10)
    ) -> Self {
        .init(
            maximumAttempts: maximumAttempts,
            wallClockBudget: wallClockBudget,
            attemptTimeout: attemptTimeout,
            retryDelay: retryDelay
        )
    }
}

/// Containment records locally first. Endpoint persistence gets three attempts
/// and at most 250 ms after the result is computed. The durable recorder
/// installs the operation's structured discard marker before attempting to
/// replace it with records, so an abandoned or one-shot-exit operation loses
/// at most `capacity` buffered records over this 250 ms interval. Overflow is
/// already cardinality-accounted and travels in the same marker.
///
/// The pre-admission cases have distinct contract treatment. A nil recorder
/// and an inactive stream need no sequence reservation: control-plane policy
/// selected that state, so containment absence during that policy window is
/// expected. Lock refusal uses this buffer's bounded contention retry; after
/// that retry is exhausted, its loss is accepted as unattributable within the
/// stated `capacity` and 250 ms bound. Sequence gaps are telemetry-integrity
/// signals, not tamper evidence: a local administrator can hold the lock,
/// delete state, or stop the daemon, and BrewMDM makes no complete-containment
/// claim on user-controlled machines. Independently, the control plane knows
/// which containment commands it issued, so absence of any containment signal
/// is itself a detection signal that does not depend on this outbox.
package final class ContainmentEndpointLogBuffer: BrewMDMEndpointLogging,
    @unchecked Sendable
{
    package static let maximumFlushAttempts = 3
    package static let maximumFlushDuration: Duration = .milliseconds(250)
    private static let maximumObservationIntervalNanoseconds: UInt64 = 250_000_000

    private struct PendingRecord: Sendable {
        let record: BrewMDMEndpointLogRecord
        let observedAtUnixNanoseconds: UInt64
    }

    private struct LossWork: Sendable {
        let id: UUID
        let record: BrewMDMEndpointLogRecord
        let count: UInt64
        let firstObservedAtUnixNanoseconds: UInt64
        let lastObservedAtUnixNanoseconds: UInt64
    }

    private struct LossWindow: Sendable {
        let id: UUID
        var count: UInt64
        let firstObservedAtUnixNanoseconds: UInt64
        var lastObservedAtUnixNanoseconds: UInt64
    }

    private struct FlushWork: Sendable {
        let operation: ContainmentEndpointLogOperation
        let losses: [LossWork]
    }

    private enum AttemptResult: Sendable {
        case completed
        case failed
        case timedOut
    }

    private static let lossLogger = Logger(
        subsystem: BrewMDMAgentBuild.variant.productIdentifierPrefix,
        category: "containment-endpoint-log-loss"
    )

    private let lock = NSLock()
    private let base: any BrewMDMEndpointLogging
    private let recorder: (any EndpointLogStreamRecording)?
    private let capacity: Int
    private let retryPolicy: ContainmentEndpointLogRetryPolicy
    private let unixNanoseconds: @Sendable () -> UInt64
    private let fallbackLossMarker: @Sendable (ContainmentEndpointLogDiscardMarker) -> Void
    private var pending: [PendingRecord] = []
    // Overflow retains at most one exemplar record per severity. Observation
    // windows add only timestamps and exact counts, so partitioning them does
    // not increase the retained-record bound.
    private var lossExemplars: [BrewMDMEndpointLogRecord?] = [nil, nil, nil]
    private var lossWindows: [[LossWindow]] = [[], [], []]
    private var flushInProgress = false

    package init(
        base: any BrewMDMEndpointLogging,
        recorder: (any EndpointLogStreamRecording)?,
        capacity: Int = EndpointLogStreamLimitsV1.batchRecords,
        retryPolicy: ContainmentEndpointLogRetryPolicy = .production,
        unixNanoseconds: @escaping @Sendable () -> UInt64 = {
            UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
        },
        fallbackLossMarker: (@Sendable (ContainmentEndpointLogDiscardMarker) -> Void)? = nil
    ) {
        precondition(capacity > 0)
        precondition(retryPolicy.maximumAttempts > 0)
        self.base = base
        self.recorder = recorder
        self.capacity = capacity
        self.retryPolicy = retryPolicy
        self.unixNanoseconds = unixNanoseconds
        self.fallbackLossMarker = fallbackLossMarker ?? Self.recordFallbackLossMarker
    }

    package func record(_ record: BrewMDMEndpointLogRecord) {
        base.record(record)
        let observedAt = unixNanoseconds()
        lock.withLock {
            guard pending.count < capacity else {
                let index = Self.lossIndex(record.level)
                lossExemplars[index] = lossExemplars[index] ?? record
                if let last = lossWindows[index].last,
                   observedAt >= last.firstObservedAtUnixNanoseconds,
                   observedAt - last.firstObservedAtUnixNanoseconds
                    <= Self.maximumObservationIntervalNanoseconds
                {
                    if lossWindows[index][lossWindows[index].count - 1].count < UInt64.max {
                        lossWindows[index][lossWindows[index].count - 1].count += 1
                    }
                    lossWindows[index][lossWindows[index].count - 1]
                        .lastObservedAtUnixNanoseconds = observedAt
                } else {
                    lossWindows[index].append(.init(
                        id: UUID(),
                        count: 1,
                        firstObservedAtUnixNanoseconds: observedAt,
                        lastObservedAtUnixNanoseconds: observedAt
                    ))
                }
                return
            }
            pending.append(.init(record: record, observedAtUnixNanoseconds: observedAt))
        }
    }

    package func flush() async {
        guard let cutoff = flushCutoff() else { return }
        while let work = beginFlush(through: cutoff) {
            await flush(work)
        }
    }

    private func flush(_ work: FlushWork) async {
        let clock = ContinuousClock()
        let started = clock.now
        var attempts = 0
        var completed = false
        while attempts < retryPolicy.maximumAttempts,
              started.duration(to: clock.now) < retryPolicy.wallClockBudget
        {
            attempts += 1
            let elapsed = started.duration(to: clock.now)
            let remaining = retryPolicy.wallClockBudget - elapsed
            let timeout = min(retryPolicy.attemptTimeout, remaining)
            let result = await attempt(work.operation, timeout: timeout)
            switch result {
            case .completed:
                completed = true
            case .failed, .timedOut:
                break
            }
            if completed { break }
            guard attempts < retryPolicy.maximumAttempts else { break }
            let afterAttempt = started.duration(to: clock.now)
            guard afterAttempt < retryPolicy.wallClockBudget else { break }
            let delay = min(retryPolicy.retryDelay, retryPolicy.wallClockBudget - afterAttempt)
            try? await Task.sleep(for: delay)
        }

        // The recorder makes success and post-admission failure durable. A
        // pre-admission lock refusal can remain unattributable after this
        // bounded retry; this best-effort alarm must never extend the deadline
        // or turn that accepted bounded loss into a conservation promise.
        if !completed {
            fallbackLossMarker(work.operation.discardMarker)
        }
        finish()
    }

    private func flushCutoff() -> UInt64? {
        lock.withLock {
            let observed = pending.map(\.observedAtUnixNanoseconds)
                + lossWindows.flatMap { $0.map(\.lastObservedAtUnixNanoseconds) }
            return observed.max()
        }
    }

    private func beginFlush(through cutoff: UInt64) -> FlushWork? {
        lock.withLock {
            guard !flushInProgress else { return nil }
            let pendingFirstObserved = pending.first.flatMap { pending in
                pending.observedAtUnixNanoseconds <= cutoff
                    ? pending.observedAtUnixNanoseconds : nil
            }
            let firstObserved = (
                pendingFirstObserved.map { [$0] } ?? []
            ) + lossWindows.compactMap { windows in
                windows.first.flatMap { window in
                    window.firstObservedAtUnixNanoseconds <= cutoff
                        ? window.firstObservedAtUnixNanoseconds : nil
                }
            }
            guard let windowStart = firstObserved.min() else { return nil }
            let windowEnd = windowStart + Self.maximumObservationIntervalNanoseconds
            let selectedPending = pending.prefix { pending in
                pending.observedAtUnixNanoseconds >= windowStart
                    && pending.observedAtUnixNanoseconds <= windowEnd
                    && pending.observedAtUnixNanoseconds <= cutoff
            }.map { $0 }
            let losses = lossWindows.enumerated().flatMap { index, windows in
                guard let exemplar = lossExemplars[index] else { return [LossWork]() }
                return windows.prefix {
                    $0.firstObservedAtUnixNanoseconds >= windowStart
                        && $0.lastObservedAtUnixNanoseconds <= windowEnd
                        && $0.lastObservedAtUnixNanoseconds <= cutoff
                }.map { window in
                    LossWork(
                        id: window.id,
                        record: exemplar,
                        count: window.count,
                        firstObservedAtUnixNanoseconds: window.firstObservedAtUnixNanoseconds,
                        lastObservedAtUnixNanoseconds: window.lastObservedAtUnixNanoseconds
                    )
                }
            }
            guard !selectedPending.isEmpty || !losses.isEmpty else { return nil }
            let operationFirstObserved = (
                selectedPending.map(\.observedAtUnixNanoseconds)
                    + losses.map(\.firstObservedAtUnixNanoseconds)
            ).min() ?? windowStart
            let operationLastObserved = (
                selectedPending.map(\.observedAtUnixNanoseconds)
                    + losses.map(\.lastObservedAtUnixNanoseconds)
            ).max() ?? windowStart
            let operation = ContainmentEndpointLogOperation(
                id: UUID(),
                records: selectedPending.map(\.record),
                losses: losses.map { .init(source: $0.record, count: $0.count) },
                firstObservedAtUnixNanoseconds: min(operationFirstObserved, operationLastObserved),
                lastObservedAtUnixNanoseconds: max(operationFirstObserved, operationLastObserved)
            )
            // Detach selected state before awaiting persistence. Later
            // overflow must start a distinct window, never change this
            // emitted operation or reuse its observation interval.
            pending.removeFirst(selectedPending.count)
            for loss in losses {
                guard let severity = lossWindows.indices.first(where: { index in
                    lossWindows[index].contains { $0.id == loss.id }
                }), let index = lossWindows[severity].firstIndex(where: { $0.id == loss.id })
                else { preconditionFailure("selected loss window vanished before emission") }
                lossWindows[severity].remove(at: index)
                if lossWindows[severity].isEmpty {
                    lossExemplars[severity] = nil
                }
            }
            flushInProgress = true
            return .init(
                operation: operation,
                losses: losses
            )
        }
    }

    private func attempt(
        _ operation: ContainmentEndpointLogOperation,
        timeout: Duration
    ) async -> AttemptResult {
        guard let recorder else {
            return .failed
        }
        let (events, continuation) = AsyncStream<AttemptResult>.makeStream()
        let recording = Task {
            do {
                try await recorder.recordContainment(operation)
                continuation.yield(.completed)
            } catch {
                continuation.yield(.failed)
            }
        }
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            continuation.yield(.timedOut)
        }
        var iterator = events.makeAsyncIterator()
        let result = await iterator.next() ?? .timedOut
        continuation.finish()
        recording.cancel()
        timeoutTask.cancel()
        return result
    }

    private static func recordFallbackLossMarker(
        _ marker: ContainmentEndpointLogDiscardMarker
    ) {
        lossLogger.error(
            """
            event=containment-endpoint-log-loss \
            operation_id=\(marker.operationID.uuidString, privacy: .public) \
            record_count=\(marker.recordCount, privacy: .public) \
            first_observed_unix_nano=\(marker.firstObservedAtUnixNanoseconds, privacy: .public) \
            last_observed_unix_nano=\(marker.lastObservedAtUnixNanoseconds, privacy: .public)
            """
        )
    }

    private func finish() {
        lock.withLock {
            flushInProgress = false
        }
    }

    private static func lossIndex(_ level: BrewMDMEndpointLogLevel) -> Int {
        switch level {
        case .debug: 0
        case .info: 1
        case .error: 2
        }
    }
}
