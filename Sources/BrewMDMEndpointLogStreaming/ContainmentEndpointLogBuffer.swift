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
    package var now: @Sendable () -> ContinuousClock.Instant = { .now }
    package var waitUntil: @Sendable (ContinuousClock.Instant) async -> Void = { deadline in
        try? await Task.sleep(until: deadline, clock: .continuous)
    }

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
/// and at most 250 ms after the result is computed. A nonblocking durable
/// recorder-construction failure consumes one of those attempts, within that
/// same wall-clock deadline. The durable recorder installs the operation's
/// structured discard marker before attempting to replace it with records, so
/// an abandoned or one-shot-exit operation loses at most `capacity` buffered
/// records over this 250 ms interval. Overflow is already
/// cardinality-accounted and travels in the same marker. Its metadata retains
/// at most eight windows per severity; metadata pressure immediately emits the
/// oldest exact window as the existing best-effort structured loss marker.
///
/// The pre-admission cases have distinct contract treatment. A nil recorder
/// and an inactive stream need no sequence reservation: control-plane policy
/// selected that state, so containment absence during that policy window is
/// expected. Lock refusal uses this buffer's bounded contention retry; after
/// that retry is exhausted, its loss is accepted as unattributable within the
/// stated `capacity` and 250 ms observation/flush bounds. Sequence gaps are
/// telemetry-integrity signals, not tamper evidence: a local administrator can
/// hold the lock, delete state, or stop the daemon, and BrewMDM makes no
/// complete-containment claim on user-controlled machines. Independently, the
/// control plane knows which containment commands it issued, so absence of any
/// containment signal is itself a detection signal that does not depend on this
/// outbox.
package final class ContainmentEndpointLogBuffer: BrewMDMEndpointLogging,
    @unchecked Sendable
{
    package static let maximumFlushAttempts = 3
    package static let maximumFlushDuration: Duration = .milliseconds(250)
    private static let maximumObservationIntervalNanoseconds: UInt64 = 250_000_000
    private static let maximumLossWindowsPerSeverity = 8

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
        case inactiveStream
        case configuredUnavailable
        case recorderConstructionFailed
        case recordingFailed
        case timedOut
    }

    private static let lossLogger = Logger(
        subsystem: BrewMDMAgentBuild.variant.productIdentifierPrefix,
        category: "containment-endpoint-log-loss"
    )

    private let lock = NSLock()
    private let base: any BrewMDMEndpointLogging
    private var recorder: (any EndpointLogStreamRecording)?
    private let recorderFactory: (@Sendable () throws -> any EndpointLogStreamRecording)?
    private let capacity: Int
    private let retryPolicy: ContainmentEndpointLogRetryPolicy
    // This is UInt64.max in production. Tests lower it to exercise the
    // rollover path rather than claiming an unrepresentable count is exact.
    private let maximumRepresentableLossCount: UInt64
    private let unixNanoseconds: @Sendable () -> UInt64
    // This is an observer seam for tests only. Production always attempts the
    // Unified Log marker before it can notify this callback.
    private let fallbackMarkerObserver: (@Sendable (ContainmentEndpointLogDiscardMarker) -> Void)?
    private var pending: [PendingRecord] = []
    // Overflow retains at most one exemplar record and eight timestamp/count
    // windows per severity. Pressure emits one complete window immediately,
    // so stored metadata never coalesces a longer observation interval.
    private var lossExemplars: [BrewMDMEndpointLogRecord?] = [nil, nil, nil]
    private var lossWindows: [[LossWindow]] = [[], [], []]
    private var flushInProgress = false
    private var flushSessionActive = false
    private var acceptsRecords = true

    package init(
        base: any BrewMDMEndpointLogging,
        recorder: (any EndpointLogStreamRecording)?,
        recorderFactory: (@Sendable () throws -> any EndpointLogStreamRecording)? = nil,
        capacity: Int = EndpointLogStreamLimitsV1.batchRecords,
        retryPolicy: ContainmentEndpointLogRetryPolicy = .production,
        maximumRepresentableLossCount: UInt64 = .max,
        unixNanoseconds: @escaping @Sendable () -> UInt64 = {
            UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
        },
        fallbackLossMarker: (@Sendable (ContainmentEndpointLogDiscardMarker) -> Void)? = nil
    ) {
        precondition(capacity > 0)
        precondition(retryPolicy.maximumAttempts > 0)
        precondition(maximumRepresentableLossCount > 0)
        self.base = base
        self.recorder = recorder
        self.recorderFactory = recorderFactory
        self.capacity = capacity
        self.retryPolicy = retryPolicy
        self.maximumRepresentableLossCount = maximumRepresentableLossCount
        self.unixNanoseconds = unixNanoseconds
        self.fallbackMarkerObserver = fallbackLossMarker
    }

    package func record(_ record: BrewMDMEndpointLogRecord) {
        base.record(record)
        let observedAt = unixNanoseconds()
        let markers = lock.withLock { () -> [ContainmentEndpointLogDiscardMarker] in
            guard acceptsRecords else {
                let marker = Self.discardMarker(
                    for: record,
                    observedAtUnixNanoseconds: observedAt
                )
                // The real marker attempt is synchronous while this discard
                // is still owned by the buffer. An observer runs later,
                // outside the main lock.
                Self.recordFallbackLossMarker(marker)
                return [marker]
            }
            guard pending.count < capacity else {
                let index = Self.lossIndex(record.level)
                lossExemplars[index] = lossExemplars[index] ?? record
                let windows = lossWindows[index]
                if let lastIndex = windows.indices.last,
                   observedAt >= windows[lastIndex].firstObservedAtUnixNanoseconds,
                   observedAt - windows[lastIndex].firstObservedAtUnixNanoseconds
                    <= Self.maximumObservationIntervalNanoseconds,
                   windows[lastIndex].count < maximumRepresentableLossCount
                {
                    Self.addOverflowObservation(
                        observedAt,
                        to: &lossWindows[index][lastIndex]
                    )
                    return []
                }

                var discarded: [ContainmentEndpointLogDiscardMarker] = []
                if let lastIndex = windows.indices.last,
                   windows[lastIndex].count == maximumRepresentableLossCount
                {
                    let marker = Self.discardMarker(
                        for: windows[lastIndex],
                        exemplar: lossExemplars[index]!
                    )
                    // Do not release the full window's ownership until the
                    // production Unified Log attempt has been made.
                    Self.recordFallbackLossMarker(marker)
                    discarded.append(marker)
                    lossWindows[index].remove(at: lastIndex)
                } else if windows.count == Self.maximumLossWindowsPerSeverity {
                    let oldest = windows[windows.startIndex]
                    let marker = Self.discardMarker(
                        for: oldest,
                        exemplar: lossExemplars[index]!
                    )
                    Self.recordFallbackLossMarker(marker)
                    discarded.append(marker)
                    lossWindows[index].removeFirst()
                }

                // Either a complete count window or the oldest metadata
                // window was emitted above, so this new observation always
                // starts a finite, independently attributable interval.
                lossWindows[index].append(.init(
                    id: UUID(),
                    count: 1,
                    firstObservedAtUnixNanoseconds: observedAt,
                    lastObservedAtUnixNanoseconds: observedAt
                ))
                return discarded
            }
            pending.append(.init(record: record, observedAtUnixNanoseconds: observedAt))
            return []
        }
        notifyFallbackMarkerObservers(markers)
    }

    package func flush() async {
        let deadline = retryPolicy.now().advanced(by: retryPolicy.wallClockBudget)
        guard await beginFlushSession(deadline: deadline) else { return }
        var cutoff: UInt64?
        var fallbackMarkers: [ContainmentEndpointLogDiscardMarker] = []
        while let work = beginFlush(cutoff: &cutoff) {
            if let marker = await flush(work, deadline: deadline) {
                fallbackMarkers.append(marker)
            }
        }
        fallbackMarkers += discardInFlightTail()
        // Tail admission is sealed before an injectable observer gets a
        // chance to block. The production marker was already attempted.
        notifyFallbackMarkerObservers(fallbackMarkers)
    }

    private func flush(
        _ work: FlushWork,
        deadline: ContinuousClock.Instant
    ) async -> ContainmentEndpointLogDiscardMarker? {
        var attempts = 0
        var completed = false
        var reason = "unconfirmed"
        while attempts < retryPolicy.maximumAttempts,
              retryPolicy.now() < deadline
        {
            attempts += 1
            let attemptDeadline = min(deadline, retryPolicy.now().advanced(by: retryPolicy.attemptTimeout))
            let result = await attempt(work.operation, deadline: attemptDeadline)
            switch result {
            case .completed:
                completed = true
            case .inactiveStream:
                // A previous timeout could still have admitted the operation.
                if attempts == 1 { reason = "stream-inactive" }
                attempts = retryPolicy.maximumAttempts
            case .configuredUnavailable:
                // This is policy-selected absence, not a failed factory or
                // an accepted recorder lock refusal. It has no retry path.
                attempts = retryPolicy.maximumAttempts
            case .recorderConstructionFailed, .recordingFailed, .timedOut:
                break
            }
            if completed { break }
            guard attempts < retryPolicy.maximumAttempts else { break }
            guard retryPolicy.now() < deadline else { break }
            let delay = min(retryPolicy.retryDelay, retryPolicy.now().duration(to: deadline))
            try? await Task.sleep(for: delay)
        }

        // The recorder makes success and post-admission failure durable. A
        // pre-admission lock refusal can remain unattributable after this
        // bounded retry; this best-effort alarm must never extend the deadline
        // or turn that accepted bounded loss into a conservation promise.
        if !completed {
            let marker = work.operation.discardMarker
            Self.recordFallbackLossMarker(marker, reason: reason)
            finish()
            return marker
        }
        finish()
        return nil
    }

    private func beginFlush(cutoff: inout UInt64?) -> FlushWork? {
        lock.withLock {
            guard !flushInProgress else { return nil }
            if cutoff == nil {
                let observed = pending.map(\.observedAtUnixNanoseconds)
                    + lossWindows.flatMap { $0.map(\.lastObservedAtUnixNanoseconds) }
                cutoff = observed.max()
            }
            guard let cutoff else { return nil }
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
            let windowEnd = Self.observationWindowEnd(startingAt: windowStart)
            let selectedPending = pending.prefix { pending in
                pending.observedAtUnixNanoseconds >= windowStart
                    && pending.observedAtUnixNanoseconds <= windowEnd
                    && pending.observedAtUnixNanoseconds <= cutoff
            }.map { $0 }
            let losses = lossWindows.enumerated().flatMap { index, windows in
                guard let exemplar = lossExemplars[index] else { return [LossWork]() }
                return windows.prefix {
                    $0.firstObservedAtUnixNanoseconds >= windowStart
                        && $0.firstObservedAtUnixNanoseconds <= windowEnd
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
        deadline: ContinuousClock.Instant
    ) async -> AttemptResult {
        let (events, continuation) = AsyncStream<AttemptResult>.makeStream()
        let recording = Task {
            switch await self.recorderForAttempt(deadline: deadline) {
            case .configuredUnavailable:
                continuation.yield(.configuredUnavailable)
            case .factoryFailed:
                continuation.yield(.recorderConstructionFailed)
            case let .recorder(recorder):
                // A synchronous factory can ignore cancellation. Do not let
                // one that completes after this attempt's deadline admit or
                // persist an operation after the fallback has been emitted.
                guard !Task.isCancelled, self.retryPolicy.now() < deadline else { return }
                do {
                    try await recorder.recordContainment(operation)
                    continuation.yield(.completed)
                } catch EndpointLogStreamError.inactiveStream {
                    continuation.yield(.inactiveStream)
                } catch {
                    continuation.yield(.recordingFailed)
                }
            }
        }
        let timeoutTask = Task {
            await self.retryPolicy.waitUntil(deadline)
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

    // A first-attempt policy refusal reserves no sequence. Keep its diagnostic
    // count, but only raise an error when records could actually be missing.
    static func markerLevel(reason: String) -> OSLogType {
        reason == "stream-inactive" ? .debug : .error
    }

    private static func recordFallbackLossMarker(
        _ marker: ContainmentEndpointLogDiscardMarker,
        reason: String = "buffer-discard"
    ) {
        // Logger is the in-process Unified Logging emission API. The
        // /usr/bin/log executable only queries or configures that store, so it
        // cannot replace this synchronous marker attempt.
        let level = markerLevel(reason: reason)
        lossLogger.log(level: level,
            """
            event=containment-endpoint-log-loss \
            operation_id=\(marker.operationID.uuidString, privacy: .public) \
            record_count=\(marker.recordCount, privacy: .public) \
            first_observed_unix_nano=\(marker.firstObservedAtUnixNanoseconds, privacy: .public) \
            last_observed_unix_nano=\(marker.lastObservedAtUnixNanoseconds, privacy: .public) \
            reason=\(reason, privacy: .public)
            """
        )
    }

    private func finish() {
        lock.withLock {
            flushInProgress = false
        }
    }

    private func beginFlushSession(deadline: ContinuousClock.Instant) async -> Bool {
        while retryPolicy.now() < deadline {
            if let started = tryBeginFlushSession() {
                return started
            }
            await Task.yield()
        }
        return false
    }

    private func tryBeginFlushSession() -> Bool? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        guard !flushSessionActive,
              !pending.isEmpty || lossWindows.contains(where: { !$0.isEmpty })
        else { return false }
        flushSessionActive = true
        return true
    }

    private func notifyFallbackMarkerObservers(
        _ markers: [ContainmentEndpointLogDiscardMarker]
    ) {
        for marker in markers {
            fallbackMarkerObserver?(marker)
        }
    }

    /// A containment executor has no owner after its one-shot flush returns.
    /// Freeze later arrivals into best-effort loss markers rather than leaving
    /// a mutable overflow window in memory for process exit to erase.
    private func discardInFlightTail() -> [ContainmentEndpointLogDiscardMarker] {
        lock.withLock { acceptsRecords = false }
        var cutoff: UInt64?
        var fallbackMarkers: [ContainmentEndpointLogDiscardMarker] = []
        while let work = beginFlush(cutoff: &cutoff) {
            let marker = work.operation.discardMarker
            // The production attempt is complete before this in-flight work
            // is released and before an observer can block.
            Self.recordFallbackLossMarker(marker)
            fallbackMarkers.append(marker)
            finish()
        }
        lock.withLock { flushSessionActive = false }
        return fallbackMarkers
    }

    private enum RecorderAttempt: Sendable {
        case recorder(any EndpointLogStreamRecording)
        case configuredUnavailable
        case factoryFailed
    }

    private func recorderForAttempt(deadline: ContinuousClock.Instant) async -> RecorderAttempt {
        if let recorder = lock.withLock({ recorder }) { return .recorder(recorder) }
        guard let recorderFactory else { return .configuredUnavailable }
        // The synchronous factory may block in filesystem work. Keep the
        // cooperative executor available to enforce the original deadline.
        let built: (any EndpointLogStreamRecording)? = await withCheckedContinuation { continuation in
            DispatchQueue(label: "app.brewmdm.endpoint-log-construction").async {
                guard self.retryPolicy.now() < deadline else { return continuation.resume(returning: nil) }
                continuation.resume(returning: try? recorderFactory())
            }
        }
        guard let built, !Task.isCancelled, self.retryPolicy.now() < deadline else { return .factoryFailed }
        return lock.withLock {
            if let recorder { return .recorder(recorder) }
            recorder = built
            return .recorder(built)
        }
    }

    private static func addOverflowObservation(
        _ observedAt: UInt64,
        to window: inout LossWindow
    ) {
        window.count += 1
        // Clock rollback and concurrently supplied test timestamps must never
        // make an already-recorded observation interval end move backward.
        window.lastObservedAtUnixNanoseconds = max(
            window.lastObservedAtUnixNanoseconds,
            observedAt
        )
    }

    private static func observationWindowEnd(startingAt start: UInt64) -> UInt64 {
        start > UInt64.max - maximumObservationIntervalNanoseconds
            ? UInt64.max
            : start + maximumObservationIntervalNanoseconds
    }

    private static func discardMarker(
        for window: LossWindow,
        exemplar: BrewMDMEndpointLogRecord
    ) -> ContainmentEndpointLogDiscardMarker {
        ContainmentEndpointLogOperation(
            id: window.id,
            records: [],
            losses: [.init(source: exemplar, count: window.count)],
            firstObservedAtUnixNanoseconds: window.firstObservedAtUnixNanoseconds,
            lastObservedAtUnixNanoseconds: window.lastObservedAtUnixNanoseconds
        ).discardMarker
    }

    private static func discardMarker(
        for record: BrewMDMEndpointLogRecord,
        observedAtUnixNanoseconds: UInt64
    ) -> ContainmentEndpointLogDiscardMarker {
        ContainmentEndpointLogOperation(
            id: UUID(),
            records: [record],
            losses: [],
            firstObservedAtUnixNanoseconds: observedAtUnixNanoseconds,
            lastObservedAtUnixNanoseconds: observedAtUnixNanoseconds
        ).discardMarker
    }

    private static func lossIndex(_ level: BrewMDMEndpointLogLevel) -> Int {
        switch level {
        case .debug: 0
        case .info: 1
        case .error: 2
        }
    }
}
