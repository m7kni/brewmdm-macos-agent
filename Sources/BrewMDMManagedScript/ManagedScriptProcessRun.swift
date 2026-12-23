import Darwin
import Dispatch

package enum ManagedScriptProcessEnd: Equatable, Sendable {
    case exited
    case timedOut
    /// The caller asked for the end.
    case stopped
    case outputUnavailable
}

/// One started script and its two output pipes. The script is reaped last, after
/// everything it started has been ended. Until then its identifier, and the group
/// and session named after it, stay its own. The script must lead its own session.
package struct ManagedScriptProcessRun {
    /// Enough reads to empty a full pipe once the script has exited, and no
    /// more, so a process it left writing cannot hold the run open.
    private static let finalReads = 16
    private static let readBytes = 16 * 1024
    private static let treeIntervalNanoseconds: UInt64 = 100_000_000

    private let leader: pid_t
    private var standardOutputRead: Int32
    private var standardErrorRead: Int32
    private var readFailed = false
    private var tree: ManagedScriptProcessTree
    package private(set) var standardOutput: ManagedScriptOutputCapture
    package private(set) var standardError: ManagedScriptOutputCapture

    /// Takes over both descriptors, which must not block.
    package init(
        leader: pid_t, standardOutputRead: Int32, standardErrorRead: Int32, outputBytes: Int,
        scope: ManagedScriptProcessTree.Scope
    ) {
        self.leader = leader
        self.standardOutputRead = standardOutputRead
        self.standardErrorRead = standardErrorRead
        tree = ManagedScriptProcessTree(child: leader, scope: scope)
        standardOutput = ManagedScriptOutputCapture(limit: outputBytes)
        standardError = ManagedScriptOutputCapture(limit: outputBytes)
    }

    /// Both closures are asked again and again. The first gets the uptime in nanoseconds.
    package mutating func waitForEnd(
        hasExpired: (UInt64) -> Bool, shouldStop: () -> Bool
    ) -> ManagedScriptProcessEnd {
        var nextObservation: UInt64 = 0
        while true {
            if shouldStop() { return .stopped }
            drainBoth(reads: 1)
            if readFailed { return .outputUnavailable }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= nextObservation {
                tree.observe()
                nextObservation = now + Self.treeIntervalNanoseconds
            }
            if leaderHasExited {
                drainBoth(reads: Self.finalReads)
                return readFailed ? .outputUnavailable : .exited
            }
            if hasExpired(now) { return .timedOut }
            waitForOutput()
        }
    }

    /// Ends the script and everything it left running, closes the pipes and
    /// returns the script's wait status, and whether nothing of it is left.
    package mutating func endEverything() -> (waitStatus: Int32?, nothingLeft: Bool) {
        // A copy, because the closure below changes the rest of this value.
        var ending = tree
        let nothingLeft = ending.end {
            discardOutput()
            waitForOutput()
        }
        tree = ending
        Self.close(&standardOutputRead)
        Self.close(&standardErrorRead)
        return (reapLeader(), nothingLeft)
    }

    /// True once the script has exited. It is left unreaped.
    private var leaderHasExited: Bool {
        while true {
            var information = siginfo_t()
            let result = waitid(P_PID, id_t(leader), &information, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 { return information.si_pid == leader }
            // Not this process's child any more: there is nothing left to wait for.
            if errno != EINTR { return true }
        }
    }

    private func reapLeader() -> Int32? {
        var status: Int32 = 0
        while true {
            let result = waitpid(leader, &status, 0)
            if result == leader { return status }
            if result < 0, errno == EINTR { continue }
            return nil
        }
    }

    private mutating func drainBoth(reads: Int) {
        Self.drain(&standardOutputRead, reads: reads, failed: &readFailed, into: &standardOutput)
        Self.drain(&standardErrorRead, reads: reads, failed: &readFailed, into: &standardError)
    }

    private mutating func discardOutput() {
        var ignored = false
        var discarded = ManagedScriptOutputCapture(limit: 0)
        Self.drain(&standardOutputRead, reads: Self.finalReads, failed: &ignored, into: &discarded)
        Self.drain(&standardErrorRead, reads: Self.finalReads, failed: &ignored, into: &discarded)
    }

    private static func drain(
        _ descriptor: inout Int32,
        reads: Int,
        failed: inout Bool,
        into capture: inout ManagedScriptOutputCapture
    ) {
        var remaining = reads
        var buffer = [UInt8](repeating: 0, count: readBytes)
        defer { buffer.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, $0.count) } }
        while descriptor >= 0, remaining > 0 {
            let source = descriptor
            let count = buffer.withUnsafeMutableBytes { Darwin.read(source, $0.baseAddress, $0.count) }
            if count > 0 {
                remaining -= 1
                buffer.withUnsafeBytes { capture.append(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            } else if count == 0 {
                capture.markEndOfStream()
                Self.close(&descriptor)
            } else if errno != EINTR {
                if errno != EAGAIN, errno != EWOULDBLOCK { failed = true }
                return
            }
        }
    }

    private func waitForOutput() {
        var descriptors = [standardOutputRead, standardErrorRead]
            .filter { $0 >= 0 }
            .map { pollfd(fd: $0, events: Int16(POLLIN | POLLHUP), revents: 0) }
        guard !descriptors.isEmpty else {
            usleep(10_000)
            return
        }
        _ = descriptors.withUnsafeMutableBufferPointer {
            Darwin.poll($0.baseAddress, nfds_t($0.count), 20)
        }
    }

    private static func close(_ descriptor: inout Int32) {
        guard descriptor >= 0 else { return }
        _ = Darwin.close(descriptor)
        descriptor = -1
    }
}
