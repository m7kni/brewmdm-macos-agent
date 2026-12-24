import Darwin
import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Test("cleanup terminates the group closes descriptors and reaps the direct child", .timeLimit(.minutes(1)))
func cleanupTerminatesClosesAndReaps() throws {
    var child = try TestProcessGroup.spawnIgnoringTermination()
    defer { child.forceCleanupIfNeeded() }

    let startedAt = DispatchTime.now().uptimeNanoseconds
    HomebrewProcessCleanup.terminateAndReap(
        child.processIdentifier,
        stdoutRead: &child.stdoutRead,
        stderrRead: &child.stderrRead
    )
    let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt

    #expect(child.stdoutRead == -1)
    #expect(child.stderrRead == -1)

    var status: Int32 = 0
    errno = 0
    #expect(waitpid(child.processIdentifier, &status, WNOHANG) == -1)
    #expect(errno == ECHILD)
    #expect(elapsed >= 5_000_000_000)
    #expect(elapsed < 10_000_000_000)
}

@Test("cleanup before pipe setup still escalates when a writer stays open", .timeLimit(.minutes(1)))
func cleanupBeforeNonblockingSetup() throws {
    var child = try TestProcessGroup.spawnIgnoringTermination()
    defer { if child.stdoutRead >= 0 || child.stderrRead >= 0 { child.forceCleanupIfNeeded() } }
    // Cancellation can arrive between spawn and the executor setting O_NONBLOCK.
    // Keep a silent writer open independently of the child, even after SIGKILL.
    var pipeEnds: [Int32] = [-1, -1]
    try #require(pipe(&pipeEnds) == 0)
    close(child.stdoutRead)
    child.stdoutRead = pipeEnds[0]
    let writer = pipeEnds[1]
    let finished = DispatchSemaphore(value: 0)
    let released = DispatchSemaphore(value: 0)
    let expired = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        if finished.wait(timeout: .now() + 10) == .timedOut {
            expired.signal()
        }
        close(writer)
        released.signal()
    }
    HomebrewProcessCleanup.terminateAndReap(
        child.processIdentifier, stdoutRead: &child.stdoutRead, stderrRead: &child.stderrRead
    )
    finished.signal()
    released.wait()
    #expect(expired.wait(timeout: .now()) == .timedOut, "cleanup blocked on a silent pipe")
    #expect(child.stdoutRead == -1)
    #expect(child.stderrRead == -1)
    var status: Int32 = 0
    let waited = waitpid(child.processIdentifier, &status, WNOHANG)
    let code = errno
    #expect(waited == -1)
    #expect(code == ECHILD)
}

@Test("a child that never reports ready is killed and reaped", .timeLimit(.minutes(1)))
func fixtureReapsAChildThatNeverReportsReady() throws {
    var processIdentifier: pid_t = 0
    do {
        var child = try TestProcessGroup.spawnIgnoringTermination(announcing: "other")
        child.forceCleanupIfNeeded()
        Issue.record("the fixture accepted the wrong line")
    } catch let TestProcessError.childNotReady(identifier) {
        processIdentifier = identifier
    }
    try #require(processIdentifier > 0)

    var status: Int32 = 0
    errno = 0
    let waited = waitpid(processIdentifier, &status, WNOHANG)
    let code = errno
    #expect(waited == -1)
    #expect(code == ECHILD)
}

private struct TestProcessGroup {
    let processIdentifier: pid_t
    var stdoutRead: Int32
    var stderrRead: Int32

    static func spawnIgnoringTermination(announcing line: String = "ready") throws -> Self {
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        // Until a group owns the descriptors, a failure closes the ones that are open.
        var handedOver = false
        defer {
            if !handedOver {
                for descriptor in stdoutPipe + stderrPipe where descriptor >= 0 { close(descriptor) }
            }
        }
        guard pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
            throw TestProcessError.setupFailed
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw TestProcessError.setupFailed
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addclose(&actions, stdoutPipe[0]) == 0,
              posix_spawn_file_actions_addclose(&actions, stderrPipe[0]) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, stdoutPipe[1]) == 0,
              posix_spawn_file_actions_addclose(&actions, stderrPipe[1]) == 0
        else {
            throw TestProcessError.setupFailed
        }

        var processIdentifier: pid_t = 0
        let arguments = [
            "/bin/sh",
            "-c",
            "trap '' TERM; echo \(line); while :; do sleep 1; done",
        ]
        let spawnResult = try HomebrewSpawnAttributes.withConfigured { attributes in
            withMutableCStringArray(arguments) { argumentPointers in
                withMutableCStringArray(["PATH=/usr/bin:/bin"]) { environmentPointers in
                    posix_spawn(
                        &processIdentifier,
                        "/bin/sh",
                        &actions,
                        &attributes,
                        argumentPointers,
                        environmentPointers
                    )
                }
            }
        }
        guard spawnResult == 0 else {
            throw TestProcessError.setupFailed
        }
        close(stdoutPipe[1])
        stdoutPipe[1] = -1
        close(stderrPipe[1])
        stderrPipe[1] = -1
        var group = Self(processIdentifier: processIdentifier, stdoutRead: stdoutPipe[0], stderrRead: stderrPipe[0])
        handedOver = true
        // A caller sends SIGTERM at once, so the shell must have set its trap first.
        guard makeNonBlocking(stdoutPipe[0]), makeNonBlocking(stderrPipe[0]), awaitReadyLine(stdoutPipe[0]) else {
            group.forceCleanupIfNeeded()
            throw TestProcessError.childNotReady(processIdentifier)
        }
        return group
    }

    mutating func forceCleanupIfNeeded() {
        _ = kill(-processIdentifier, SIGKILL)
        if stdoutRead >= 0 { close(stdoutRead); stdoutRead = -1 }
        if stderrRead >= 0 { close(stderrRead); stderrRead = -1 }
        var status: Int32 = 0
        while waitpid(processIdentifier, &status, 0) < 0, errno == EINTR {}
    }

    /// Waits up to ten seconds for the line that the shell prints once it ignores SIGTERM.
    private static func awaitReadyLine(_ descriptor: Int32) -> Bool {
        let ready = Array("ready\n".utf8)
        var pending = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        var line = [UInt8](repeating: 0, count: ready.count)
        return poll(&pending, 1, 10_000) == 1 && read(descriptor, &line, line.count) == line.count && line == ready
    }

    private static func makeNonBlocking(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
    }

    private static func withMutableCStringArray<Result>(
        _ strings: [String],
        body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Result
    ) -> Result {
        let pointers = strings.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        var terminated = pointers + [nil]
        return terminated.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }
}

private enum TestProcessError: Error {
    case setupFailed
    case childNotReady(pid_t)
}
