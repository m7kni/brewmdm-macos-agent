import Darwin
import Foundation
import os

/// Counts the server's refusals of one delivery attempt's report, and remembers on
/// disk an attempt that was given up. Some servers answer a database fault as they
/// answer a refusal, so a report is given up only after several refusals over time.
package final class HomebrewReportRefusals: Sendable {
    package static let minimumRefusals = 5
    package static let minimumSeconds: UInt64 = 300

    private struct Count {
        var attempt = ""
        var refusals = 0
        var since: UInt64 = 0
        var givenUp = ""
    }

    private let marker: URL?
    private let onGiveUp: @Sendable () -> Void
    private let count = OSAllocatedUnfairLock(initialState: Count())

    init(directory: URL, name: String, onGiveUp: @escaping @Sendable () -> Void) {
        marker = directory.appending(path: name)
        self.onGiveUp = onGiveUp
    }

    /// Counts only, for a report whose own store forgets it once given up.
    init() {
        marker = nil
        onGiveUp = {}
    }

    package func isGivenUp(_ attempt: String) -> Bool {
        if count.withLock({ $0.givenUp }) == attempt { return true }
        guard let marker else { return false }
        return (try? Data(contentsOf: marker)) == Data(attempt.utf8)
    }

    /// Records one refusal and returns true when the attempt is due to be given up.
    func refused(_ attempt: String, at now: UInt64) -> Bool {
        count.withLock { value in
            if value.attempt != attempt {
                value = Count(attempt: attempt, refusals: 0, since: now, givenUp: value.givenUp)
            }
            value.refusals += 1
            return value.refusals >= Self.minimumRefusals && now >= value.since
                && now - value.since >= Self.minimumSeconds
        }
    }

    func giveUp(_ attempt: String) {
        count.withLock { $0.givenUp = attempt }
        // A failed write costs only a repeat of the count after a restart.
        if let marker, (try? Data(attempt.utf8).write(to: marker, options: .atomic)) != nil {
            // Every file the daemon keeps here is private to it.
            _ = chmod(marker.path, S_IRUSR | S_IWUSR)
        }
        onGiveUp()
    }

    func delivered() {
        count.withLock { value in value = Count(givenUp: value.givenUp) }
    }
}
