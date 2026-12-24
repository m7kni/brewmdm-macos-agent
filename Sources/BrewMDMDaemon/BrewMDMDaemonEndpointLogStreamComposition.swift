import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CoreFoundation
import Foundation
import Synchronization
import os

package enum BrewMDMEndpointLogStreamStore {
    package static let location = URL(
        fileURLWithPath: "/private/var/db/brewmdm/endpoint-log-stream.v1.json"
    )
}

/// Daemon-side endpoint-log construction gets at most three attempts across a
/// twenty-second wall-clock budget.
/// The long-lived admission cell remains the sole owner of retained records.
package struct EndpointLogStreamConstructionRetryPolicy: Sendable {
    package let maximumAttempts: Int
    package let wallClockBudget: Duration
    package let attemptTimeout: Duration
    package let initialRetryDelay: Duration

    package static let production = Self(
        maximumAttempts: 3,
        wallClockBudget: .seconds(20),
        attemptTimeout: .seconds(5),
        initialRetryDelay: .seconds(1)
    )

    package static func testing(
        maximumAttempts: Int,
        wallClockBudget: Duration,
        attemptTimeout: Duration = .seconds(5),
        initialRetryDelay: Duration = .seconds(1)
    ) -> Self {
        .init(
            maximumAttempts: maximumAttempts,
            wallClockBudget: wallClockBudget,
            attemptTimeout: attemptTimeout,
            initialRetryDelay: initialRetryDelay
        )
    }
}

/// Constructs the daemon-side stream without delaying primary daemon work.
/// Verified policy disablement is published only after construction succeeds;
/// exhausted construction instead invokes the daemon's existing fault path.
package func constructOptionalEndpointLogStream<Value: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Value,
    retryPolicy: EndpointLogStreamConstructionRetryPolicy = .production,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
        try await Task.sleep(for: duration)
    },
    persistentFailure: @escaping @Sendable () async -> Void = {}
) async -> Value? {
    precondition(retryPolicy.maximumAttempts > 0)
    precondition(retryPolicy.attemptTimeout > .zero)
    let clock = ContinuousClock()
    let started = clock.now
    var attempts = 0
    var retryDelay = retryPolicy.initialRetryDelay

    while !Task.isCancelled,
          attempts < retryPolicy.maximumAttempts,
          started.duration(to: clock.now) < retryPolicy.wallClockBudget
    {
        attempts += 1
        let elapsed = started.duration(to: clock.now)
        let remaining = retryPolicy.wallClockBudget - elapsed
        let result = await endpointLogStreamConstructionAttempt(
            operation,
            timeout: min(retryPolicy.attemptTimeout, remaining)
        )
        switch result {
        case let .succeeded(value):
            return value
        case .cancelled:
            return nil
        case .failed, .timedOut:
            // Construction remains isolated from primary daemon work. The
            // bounded retry loop below decides whether it becomes a fault.
            break
        }

        guard !Task.isCancelled, attempts < retryPolicy.maximumAttempts else { break }
        let afterAttempt = started.duration(to: clock.now)
        guard afterAttempt < retryPolicy.wallClockBudget else { break }
        let delay = min(retryDelay, retryPolicy.wallClockBudget - afterAttempt)
        do {
            try await sleep(delay)
        } catch {
            return nil
        }
        retryDelay = min(retryDelay + retryDelay, retryPolicy.wallClockBudget)
    }

    guard !Task.isCancelled else { return nil }
    await persistentFailure()
    return nil
}

package func acquireEndpointLogStream<Value: Sendable>(
    construct: @Sendable () async -> Value?,
    sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
) async -> Value? {
    // Each construction window reports its own fault. Keep the same bounded
    // admission buffer while the disk or the shared store is unavailable.
    let maximum = UInt64(EndpointLogStreamLimitsV1.retryMaximumDelaySeconds)
    while !Task.isCancelled {
        if let outbox = await construct() { return outbox }
        guard !Task.isCancelled else { return nil }
        do {
            let delay = DaemonRetryDelay.seconds(maximum, maximum: maximum)
            try await sleep(.seconds(Int64(delay)))
        } catch {
            return nil
        }
    }
    return nil
}

/// Records exhausted outbox construction on the existing read-only daemon
/// status surface. `signingUnavailable` means no signing-capable outbox was
/// constructed; it does not attribute the local construction failure to the
/// signing key. This is deliberately distinct from an authenticated policy
/// disablement, which is published only by a constructed outbox after it has
/// applied a verified configuration.
package func publishEndpointLogStreamConstructionFailure(
    to statusStore: BrewMDMDaemonStatusStore
) {
    try? statusStore.recordEndpointLogStream(.constructionFailed)
}

private enum EndpointLogStreamConstructionAttemptResult<Value: Sendable>: Sendable {
    case succeeded(Value)
    case failed
    case timedOut
    case cancelled
}

/// Races a construction attempt against its deadline in structured
/// concurrency. Leaving this scope waits for cancellation-cooperative work,
/// so a timed-out operation cannot escape as unowned background work.
private func endpointLogStreamConstructionAttempt<Value: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Value,
    timeout: Duration
) async -> EndpointLogStreamConstructionAttemptResult<Value> {
    await withTaskGroup(
        of: EndpointLogStreamConstructionAttemptResult<Value>.self,
        returning: EndpointLogStreamConstructionAttemptResult<Value>.self
    ) { group in
        group.addTask {
            do {
                return .succeeded(try await operation())
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .failed
            }
        }
        group.addTask {
            do {
                try await Task.sleep(for: timeout)
                return .timedOut
            } catch {
                return .cancelled
            }
        }

        let result = await group.next() ?? .cancelled
        group.cancelAll()
        return result
    }
}

private final class EndpointLogAdmissionBuffer: Sendable {
    struct LossWork: Sendable {
        let record: BrewMDMEndpointLogRecord
        let count: Int
    }

    struct Work: Sendable {
        let id: UUID
        let records: [BrewMDMEndpointLogRecord]
        let losses: [LossWork]
    }

    private struct State: Sendable {
        var records: [BrewMDMEndpointLogRecord] = []
        var lossExemplars: [BrewMDMEndpointLogRecord?] = [nil, nil, nil]
        var lossCounts = [0, 0, 0]
        var inFlight: Work?
        var wakePending = false
    }

    private let capacity: Int
    private let state = Mutex(State())
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        (stream, continuation) = AsyncStream<Void>.makeStream()
    }

    func admit(_ record: BrewMDMEndpointLogRecord) {
        let shouldWake = state.withLock { state in
            if state.records.count < capacity {
                state.records.append(record)
            } else {
                let index = Self.lossIndex(record.level)
                state.lossExemplars[index] = state.lossExemplars[index] ?? record
                if state.lossCounts[index] < Int.max { state.lossCounts[index] += 1 }
            }
            guard !state.wakePending else { return false }
            state.wakePending = true
            return true
        }
        if shouldWake { continuation.yield(()) }
    }

    func take() -> Work? {
        state.withLock { state in
            guard state.inFlight == nil else { return nil }
            guard !state.records.isEmpty || state.lossCounts.contains(where: { $0 > 0 }) else {
                state.wakePending = false
                return nil
            }
            let work = Work(
                id: UUID(),
                records: state.records,
                losses: state.lossExemplars.enumerated().compactMap { index, exemplar in
                    guard let exemplar, state.lossCounts[index] > 0 else { return nil }
                    return LossWork(record: exemplar, count: state.lossCounts[index])
                }
            )
            state.records.removeAll(keepingCapacity: true)
            state.lossExemplars = [nil, nil, nil]
            state.lossCounts = [0, 0, 0]
            state.inFlight = work
            return work
        }
    }

    func complete(_ work: Work) {
        state.withLock { state in
            guard state.inFlight?.id == work.id else { return }
            state.inFlight = nil
            if state.records.isEmpty && !state.lossCounts.contains(where: { $0 > 0 }) {
                state.wakePending = false
            }
        }
    }

    func requeue(_ work: Work) {
        requeue(records: work.records, losses: work.losses, id: work.id)
    }

    func requeue(
        records workRecords: [BrewMDMEndpointLogRecord],
        losses workLosses: [LossWork],
        id: UUID? = nil
    ) {
        state.withLock { state in
            if let id {
                guard state.inFlight?.id == id else { return }
            }
            guard !workRecords.isEmpty || !workLosses.isEmpty else {
                if id != nil { state.inFlight = nil }
                return
            }
            state.records.insert(contentsOf: workRecords, at: 0)
            // Requeue must reapply the aggregate bound. `take` empties `records`
            // into the in-flight work, so `admit` refills it to `capacity` while
            // that work is outstanding; without this trim, a failed drain merges
            // both sets and retention grows by `capacity` on every retry — N, 2N,
            // 3N, every 50 ms — outside the durable outbox and the loss ledger.
            // That is AC #11's unbounded pre-outbox path.
            //
            // The tail is dropped, not the head: requeued records are older than
            // newly admitted ones and `insert(at: 0)` already places them first,
            // and `admit` above refuses the *newest* record when full. Trimming
            // the head instead would make the two paths disagree about which
            // record survives.
            if state.records.count > capacity {
                let overflow = state.records.count - capacity
                for record in state.records.suffix(overflow) {
                    let index = Self.lossIndex(record.level)
                    state.lossExemplars[index] = state.lossExemplars[index] ?? record
                    if state.lossCounts[index] < Int.max { state.lossCounts[index] += 1 }
                }
                state.records.removeLast(overflow)
            }
            for loss in workLosses {
                let index = Self.lossIndex(loss.record.level)
                state.lossExemplars[index] = state.lossExemplars[index] ?? loss.record
                let (sum, overflow) = state.lossCounts[index].addingReportingOverflow(loss.count)
                state.lossCounts[index] = overflow ? Int.max : sum
            }
            if id != nil { state.inFlight = nil }
            state.wakePending = true
        }
    }

    /// Records retained in the pre-outbox admission buffer, excluding in-flight
    /// work. Exists so the aggregate bound can be asserted directly: the defect
    /// this guards against is invisible to a conservation check, because `admit`
    /// keeps shedding to the loss ledger while retention grows behind it.
    func retainedRecordCount() -> Int {
        state.withLock { $0.records.count }
    }

    private static func lossIndex(_ level: BrewMDMEndpointLogLevel) -> Int {
        switch level {
        case .debug: 0
        case .info: 1
        case .error: 2
        }
    }
}

package final class BrewMDMEndpointLogStreamRecorderCell: Sendable {
    private struct State: Sendable {
        var recorder: (any EndpointLogStreamRecording)?
        var drainTask: Task<Void, Never>?
        var drainStarted = false
    }

    private let buffer: EndpointLogAdmissionBuffer
    private let state = Mutex(State())

    private let sleep: @Sendable (Duration) async throws -> Void
    private let healthChanged: @Sendable (Bool) -> Void

    package init(
        admissionCapacity: Int = EndpointLogStreamLimitsV1.outboxRecords,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        healthChanged: @escaping @Sendable (Bool) -> Void = { blocked in
            // Never enqueue diagnostics into the recorder that just failed.
            let logger = Logger(subsystem: BrewMDMSystemEndpointLogger.subsystem, category: BrewMDMEndpointLogComponent.daemon.rawValue)
            if blocked {
                logger.error("event=endpoint-log-recorder-blocked")
            } else {
                logger.info("event=endpoint-log-recorder-recovered")
            }
        }
    ) {
        self.sleep = sleep
        self.healthChanged = healthChanged
        buffer = EndpointLogAdmissionBuffer(capacity: admissionCapacity)
    }

    package func install(_ recorder: any EndpointLogStreamRecording) async {
        let shouldStart = state.withLock { state in
            state.recorder = recorder
            guard !state.drainStarted else { return false }
            state.drainStarted = true
            return true
        }
        guard shouldStart else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.drain()
        }
        state.withLock { $0.drainTask = task }
        buffer.continuationSignal()
    }

    package func admit(_ record: BrewMDMEndpointLogRecord) {
        guard record.component != .rootHelper else { return }
        buffer.admit(record)
    }

    package func record(_ record: BrewMDMEndpointLogRecord) async {
        admit(record)
    }

    /// Test seam for the pre-outbox aggregate bound. Read-only.
    package func admissionDepth() -> Int {
        buffer.retainedRecordCount()
    }

    private func drain() async {
        var delay = Duration.zero
        for await _ in buffer.stream {
            while let work = buffer.take() {
                guard let recorder = state.withLock({ $0.recorder }) else {
                    buffer.requeue(work)
                    return
                }
                var remainingRecords = work.records
                var remainingLosses = work.losses
                do {
                    for record in work.records {
                        try Task.checkCancellation()
                        try await recorder.record(record)
                        remainingRecords.removeFirst()
                        if delay > .zero {
                            delay = .zero
                            healthChanged(false)
                        }
                    }
                    for loss in work.losses {
                        try Task.checkCancellation()
                        try await recorder.recordLoss(loss.record, count: UInt64(loss.count))
                        remainingLosses.removeFirst()
                        if delay > .zero {
                            delay = .zero
                            healthChanged(false)
                        }
                    }
                    buffer.complete(work)
                } catch {
                    // A recorder can fail after a partial prefix. Only the
                    // uncommitted suffix is requeued, preserving admitted
                    // records and saturation accounting without duplicating
                    // durable successes.
                    buffer.requeue(
                        records: remainingRecords,
                        losses: remainingLosses,
                        id: work.id
                    )
                    if Task.isCancelled { return }
                    do {
                        if delay == .zero { healthChanged(true) }
                        delay = delay == .zero ? .milliseconds(50) : min(.seconds(30), delay + delay)
                        try await sleep(delay)
                    } catch {
                        return
                    }
                }
            }
        }
    }
}

private extension EndpointLogAdmissionBuffer {
    func continuationSignal() {
        let shouldWake = state.withLock { state in
            guard !state.wakePending else { return false }
            state.wakePending = true
            return true
        }
        if shouldWake { continuation.yield(()) }
    }
}

/// Local logging is always completed synchronously. Streaming is admitted to
/// one bounded nonblocking queue drained by one task and can never change
/// product work.
package struct BrewMDMEndpointLogStreamingLogger: BrewMDMEndpointLogging, Sendable {
    private let base: any BrewMDMEndpointLogging
    private let recorder: BrewMDMEndpointLogStreamRecorderCell

    package init(
        base: any BrewMDMEndpointLogging,
        recorder: BrewMDMEndpointLogStreamRecorderCell
    ) {
        self.base = base
        self.recorder = recorder
    }

    package func record(_ record: BrewMDMEndpointLogRecord) {
        base.record(record)
        recorder.admit(record)
    }
}

package struct BrewMDMDaemonEndpointLogStreamComposition: Sendable {
    package enum CycleResult: Equatable, Sendable {
        case idle
        case progressed
        case retrying
        case cancelled
    }

    private enum ConfigurationRefreshResult {
        case applied
        case retrying
        case cancelled
    }

    private static let configurationPollSeconds: UInt64 = 30

    private let outbox: EndpointLogStreamOutbox
    private let sessionAcquirer: any DeviceSessionAcquiring
    private let transport: any AgentHTTPTransport
    private let statusStore: BrewMDMDaemonStatusStore
    private let now: @Sendable () -> UInt64

    package init(
        outbox: EndpointLogStreamOutbox,
        sessionAcquirer: any DeviceSessionAcquiring,
        transport: any AgentHTTPTransport,
        statusStore: BrewMDMDaemonStatusStore,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.outbox = outbox
        self.sessionAcquirer = sessionAcquirer
        self.transport = transport
        self.statusStore = statusStore
        self.now = now
    }

    package func run() async {
        var retrySeconds = UInt64(EndpointLogStreamLimitsV1.retryInitialDelaySeconds)
        while !Task.isCancelled {
            let result = await runOnce()
            if result == .cancelled { return }
            let delay: UInt64
            switch result {
            case .retrying:
                delay = DaemonRetryDelay.seconds(retrySeconds, maximum: UInt64(EndpointLogStreamLimitsV1.retryMaximumDelaySeconds))
                let doubled = retrySeconds.multipliedReportingOverflow(by: 2)
                retrySeconds = min(
                    doubled.overflow ? .max : doubled.partialValue,
                    UInt64(EndpointLogStreamLimitsV1.retryMaximumDelaySeconds)
                )
            case .progressed:
                retrySeconds = UInt64(EndpointLogStreamLimitsV1.retryInitialDelaySeconds)
                delay = retrySeconds
            case .idle:
                retrySeconds = UInt64(EndpointLogStreamLimitsV1.retryInitialDelaySeconds)
                delay = Self.configurationPollSeconds
            case .cancelled:
                return
            }
            do {
                try await Task.sleep(for: .seconds(Int64(delay)))
            } catch {
                return
            }
        }
    }

    @discardableResult
    package func runOnce() async -> CycleResult {
        if Task.isCancelled { return .cancelled }
        switch await refreshConfiguration() {
        case .applied:
            break
        case .retrying:
            do {
                if try await outbox.hasVerifiedConfiguration() {
                    await publishStatus()
                } else {
                    // The absence of a first authenticated configuration is not
                    // an authenticated disabled policy. Publish retrying rather
                    // than the outbox's default disabled/healthy status so a
                    // local caller does not read it as verified disablement.
                    publishConfigurationRefreshFailure()
                }
            } catch {
                // Verification is fallible because it reads the same durable
                // outbox state as every other operation. On the first read of
                // this launch, only an eligible persisted configured fallback
                // may replace unavailable; later failures preserve live truth.
                statusStore.recordEndpointLogStreamReadFailure(now: now())
            }
            return .retrying
        case .cancelled:
            return .cancelled
        }
        if Task.isCancelled { return .cancelled }

        let pending: EndpointLogPendingBatch?
        do {
            pending = try await outbox.pendingBatch(now: now())
        } catch {
            await publishStatus()
            return .retrying
        }
        guard let pending else {
            await publishStatus()
            return .idle
        }

        let outcome: EndpointLogBatchOutcome
        do {
            let response = try await BrewMDMAuthenticatedDeviceRequest(
                sessionAcquirer: sessionAcquirer
            ).perform { credential -> AgentHTTPResponse? in
                guard try await outbox.authorizes(pending, now: now()) else { return nil }
                let response = try await transport.endpointLogBatch(
                    body: pending.requestBytes,
                    credential: credential
                )
                if response.statusCode == 401 {
                    throw AgentOperationAuthenticationError.unauthorized
                }
                return response
            }
            guard let response else {
                await publishStatus()
                return .idle
            }
            outcome = Self.batchOutcome(response, pending: pending)
        } catch is CancellationError {
            return .cancelled
        } catch AgentOperationAuthenticationError.unauthorized {
            outcome = .authenticationUnavailable
        } catch DeviceSessionAcquisitionError.cancelled {
            return .cancelled
        } catch is DeviceSessionAcquisitionError {
            outcome = .authenticationUnavailable
        } catch AgentHTTPTransportError.cancelled {
            return .cancelled
        } catch AgentHTTPTransportError.transportFailed {
            outcome = .transportRetrying
        } catch EndpointLogStreamError.lockContended {
            outcome = .transportRetrying
        } catch {
            // No authenticated terminal HTTP outcome was classified. This
            // includes local authorization/persistence failures and every
            // pre-send transport failure; the immutable batch must survive.
            outcome = .transportRetrying
        }
        do {
            try await outbox.apply(outcome: outcome)
        } catch {
            await publishStatus()
            return .retrying
        }
        await publishStatus()
        if case .transportRetrying = outcome { return .retrying }
        if case .authenticationUnavailable = outcome { return .retrying }
        return .progressed
    }

    private func refreshConfiguration() async -> ConfigurationRefreshResult {
        do {
            let response = try await BrewMDMAuthenticatedDeviceRequest(
                sessionAcquirer: sessionAcquirer
            ).perform { credential in
                let response = try await transport.endpointLogStreamConfiguration(
                    credential: credential
                )
                if response.statusCode == 401 {
                    throw AgentOperationAuthenticationError.unauthorized
                }
                return response
            }
            guard response.statusCode == 200,
                  response.contentType == "application/json",
                  response.contentEncoding == nil,
                  response.cacheControl == "no-store",
                  let configuration = Self.configuration(response.body)
            else { return .retrying }
            try await outbox.apply(configuration: configuration, now: now())
            return .applied
        } catch is CancellationError {
            return .cancelled
        } catch DeviceSessionAcquisitionError.cancelled {
            return .cancelled
        } catch AgentHTTPTransportError.cancelled {
            return .cancelled
        } catch {
            // A failed refresh never extends the last authenticated absolute
            // expiry and, critically, cannot authorize a batch upload.
            return .retrying
        }
    }

    private func publishStatus() async {
        guard let state = try? await outbox.status(now: now()),
              let health = try? await outbox.deliveryHealth()
        else {
            statusStore.recordEndpointLogStreamReadFailure(now: now())
            return
        }
        let status: BrewMDMDaemonEndpointLogStreamStatus?
        switch state {
        case .disabled:
            status = try? .init(
                state: .disabled,
                deliveryHealth: health.state,
                lastAcknowledgedSequence: health.lastAcknowledgedSequence
            )
        case .enabled(let until):
            status = try? .init(
                state: .enabled,
                expiresAt: until,
                deliveryHealth: health.state,
                lastAcknowledgedSequence: health.lastAcknowledgedSequence
            )
        case .expired(let at):
            status = try? .init(
                state: .expired,
                expiresAt: at,
                deliveryHealth: health.state,
                lastAcknowledgedSequence: health.lastAcknowledgedSequence
            )
        }
        if let status {
            try? statusStore.recordEndpointLogStream(status)
        }
    }

    private func publishConfigurationRefreshFailure() {
        try? statusStore.recordEndpointLogStream(.neverConfigured)
    }

    private static func configuration(_ data: Data) -> EndpointLogStreamConfigurationV1? {
        guard data.count <= EndpointLogStreamLimitsV1.outerIngressBytes,
              let object = try? JSONSerialization.jsonObject(with: data),
              let fields = object as? [String: Any],
              Set(fields.keys) == Set([
                "schemaId", "protocolVersion", "state", "issuedAt", "expiresAt",
                "retentionClass",
              ]),
              fields["schemaId"] as? String == EndpointLogStreamV1Constants.configurationSchemaId,
              uint64(fields["protocolVersion"]) == EndpointLogStreamV1Constants.protocolVersion,
              let rawState = fields["state"] as? String,
              let state = EndpointLogStreamStateV1(rawValue: rawState),
              let issuedAt = uint64(fields["issuedAt"]),
              let expiresAt = uint64(fields["expiresAt"]),
              let rawRetention = fields["retentionClass"] as? String,
              let retention = EndpointLogRetentionClassV1(rawValue: rawRetention)
        else { return nil }
        return .init(
            state: state,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            retentionClass: retention
        )
    }

    private static func batchOutcome(
        _ response: AgentHTTPResponse,
        pending: EndpointLogPendingBatch
    ) -> EndpointLogBatchOutcome {
        guard response.statusCode == 200 else {
            if response.statusCode == 408 || response.statusCode == 425
                || response.statusCode == 429 || response.statusCode == 503
                || (500...599).contains(response.statusCode)
            {
                return .transportRetrying
            }
            return .terminalRefusal
        }
        guard response.contentType == "application/json",
              response.contentEncoding == nil,
              response.cacheControl == "no-store",
              let object = try? JSONSerialization.jsonObject(with: response.body),
              let fields = object as? [String: Any],
              Set(fields.keys) == Set([
                "schemaId", "protocolVersion", "batchId", "firstSequence",
                "lastSequence", "receivedAt", "streamReceiptId", "disposition",
              ]),
              fields["schemaId"] as? String == EndpointLogStreamV1Constants.receiptSchemaId,
              uint64(fields["protocolVersion"]) == EndpointLogStreamV1Constants.protocolVersion,
              fields["batchId"] as? String == pending.batchID,
              fields["firstSequence"] as? String == String(pending.firstSequence),
              fields["lastSequence"] as? String == String(pending.lastSequence),
              uint64(fields["receivedAt"]) != nil,
              let receiptID = fields["streamReceiptId"] as? String,
              canonicalUUID(receiptID),
              let rawDisposition = fields["disposition"] as? String,
              let disposition = EndpointLogBatchDispositionV1(rawValue: rawDisposition)
        else { return .transportRetrying }
        switch disposition {
        case .accepted:
            return .accepted(
                batchID: pending.batchID,
                firstSequence: pending.firstSequence,
                lastSequence: pending.lastSequence
            )
        case .replayed:
            return .replayed(
                batchID: pending.batchID,
                firstSequence: pending.firstSequence,
                lastSequence: pending.lastSequence
            )
        case .refused:
            return .terminalRefusal
        }
    }

    private static func uint64(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let raw = number.stringValue
        guard let decoded = UInt64(raw), String(decoded) == raw,
              decoded <= UInt64(EndpointLogStreamLimitsV1.maximumSafeInteger)
        else { return nil }
        return decoded
    }

    private static func canonicalUUID(_ value: String) -> Bool {
        guard let parsed = UUID(uuidString: value) else { return false }
        return parsed.uuidString.lowercased() == value
    }
}
