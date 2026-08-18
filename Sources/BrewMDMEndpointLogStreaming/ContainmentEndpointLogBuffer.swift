import BrewMDMLogging
import BrewMDMProtocol
import Foundation

/// Containment always records locally, then gives endpoint streaming one
/// bounded best-effort flush that cannot delay the command result indefinitely.
package final class ContainmentEndpointLogBuffer: BrewMDMEndpointLogging,
    @unchecked Sendable
{
    private struct LossWork: Sendable {
        let record: BrewMDMEndpointLogRecord
        let count: UInt64
    }

    private let lock = NSLock()
    private let base: any BrewMDMEndpointLogging
    private let recorder: (any EndpointLogStreamRecording)?
    private let capacity: Int
    private var pending: [BrewMDMEndpointLogRecord] = []
    private var lossExemplars: [BrewMDMEndpointLogRecord?] = [nil, nil, nil]
    private var lossCounts: [UInt64] = [0, 0, 0]

    package init(
        base: any BrewMDMEndpointLogging,
        recorder: (any EndpointLogStreamRecording)?,
        capacity: Int = EndpointLogStreamLimitsV1.batchRecords
    ) {
        precondition(capacity > 0)
        self.base = base
        self.recorder = recorder
        self.capacity = capacity
    }

    package func record(_ record: BrewMDMEndpointLogRecord) {
        base.record(record)
        lock.withLock {
            guard pending.count >= capacity else {
                pending.append(record)
                return
            }
            let index = Self.lossIndex(record.level)
            lossExemplars[index] = lossExemplars[index] ?? record
            if lossCounts[index] < UInt64.max { lossCounts[index] += 1 }
        }
    }

    package func flush() async {
        let work = lock.withLock {
            let losses: [LossWork] = lossExemplars.enumerated().compactMap { index, exemplar in
                guard let exemplar, lossCounts[index] > 0 else { return nil }
                return LossWork(record: exemplar, count: lossCounts[index])
            }
            let work = (records: pending, losses: losses)
            pending.removeAll(keepingCapacity: true)
            lossExemplars = [nil, nil, nil]
            lossCounts = [0, 0, 0]
            return work
        }
        guard !work.records.isEmpty || !work.losses.isEmpty else { return }
        guard let recorder else { return }

        let (completion, signal) = AsyncStream<Void>.makeStream()
        let recording = Task {
            for record in work.records {
                guard !Task.isCancelled else { return }
                try? await recorder.record(record)
            }
            for loss in work.losses {
                guard !Task.isCancelled else { return }
                try? await recorder.recordLoss(loss.record, count: loss.count)
            }
            signal.yield()
            signal.finish()
        }
        let timeout = Task {
            try? await Task.sleep(for: .milliseconds(100))
            signal.yield()
            signal.finish()
        }
        var iterator = completion.makeAsyncIterator()
        _ = await iterator.next()
        recording.cancel()
        timeout.cancel()
    }

    private static func lossIndex(_ level: BrewMDMEndpointLogLevel) -> Int {
        switch level {
        case .debug: 0
        case .info: 1
        case .error: 2
        }
    }
}
