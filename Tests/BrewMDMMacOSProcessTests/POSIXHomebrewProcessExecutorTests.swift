import Darwin
import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Test("executor drains simultaneous stdout and stderr and reaps the child")
func executorDrainsSimultaneousPipesAndReaps() async throws {
    let spawner = FixtureHomebrewSpawner(mode: .simultaneousPipes)
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)

    let stdout = try await executor.execute(
        specification: HomebrewProcessSpecification(command: .inventory),
        environment: [:]
    )

    #expect(stdout.count == 32 * 1024)
    try expectDirectChildReaped(spawner.processIdentifier)
}

@Test("read-only execution preserves a real nonzero process exit status")
func readOnlyExecutionCapturesNonzeroExitStatus() async throws {
    let spawner = FixtureHomebrewSpawner(mode: .exitedNonZero)
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let offer = try commandOffer(subcommand: "doctor", mutating: false, target: nil)

    let execution = await executor.executeReadOnlyCommand(
        specification: HomebrewProcessSpecification(
            readOnlyCommand: try HomebrewReadOnlyCommand(offer: offer)
        ),
        environment: [:]
    )

    #expect(execution.exitStatus == 2)
    #expect(execution.capture.summary.termination == "exited-nonzero")
    #expect(!execution.capture.truncated)
    try expectDirectChildReaped(spawner.processIdentifier)
}

@Test("read-only execution drains and truncates capture without changing exit status")
func readOnlyExecutionTruncatesBoundedCapture() async throws {
    let spawner = FixtureHomebrewSpawner(mode: .operationOutputLimitPlusOne)
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let offer = try commandOffer(subcommand: "doctor", mutating: false, target: nil)

    let execution = await executor.executeReadOnlyCommand(
        specification: HomebrewProcessSpecification(
            readOnlyCommand: try HomebrewReadOnlyCommand(offer: offer)
        ),
        environment: [:]
    )

    #expect(execution.exitStatus == 0)
    #expect(execution.capture.summary.termination == "succeeded")
    #expect(execution.capture.truncated)
    try expectDirectChildReaped(spawner.processIdentifier)
}

@Test(arguments: [FixtureHomebrewSpawner.Mode.stdoutLimitPlusOne, .stderrLimitPlusOne])
func executorRejectsExactLimitPlusOne(_ mode: FixtureHomebrewSpawner.Mode) async throws {
    let spawner = FixtureHomebrewSpawner(mode: mode)
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let expected: MacOSHomebrewProcessError = mode == .stdoutLimitPlusOne
        ? .stdoutLimitExceeded
        : .stderrLimitExceeded

    await #expect(throws: expected) {
        try await executor.execute(
            specification: HomebrewProcessSpecification(command: .version),
            environment: [:]
        )
    }
    try expectDirectChildReaped(spawner.processIdentifier)
}

@Test("timeout gives TERM grace then kills descendants and reaps direct child", .timeLimit(.minutes(1)))
func executorTimeoutKillsGroupAndReaps() async throws {
    let spawner = FixtureHomebrewSpawner(mode: .timeoutWithDescendant)
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let startedAt = DispatchTime.now().uptimeNanoseconds

    await #expect(throws: MacOSHomebrewProcessError.timedOut) {
        try await executor.execute(
            specification: HomebrewProcessSpecification(command: .version),
            environment: [:]
        )
    }

    let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
    #expect(elapsed >= 20_000_000_000)
    #expect(elapsed < 25_000_000_000)
    try expectDirectChildReaped(spawner.processIdentifier)
    try await expectProcessGone(spawner.descendantProcessIdentifier)
}

@Test("caller cancellation terminates and reaps with a fixed error", .timeLimit(.minutes(1)))
func executorPropagatesCancellation() async throws {
    let spawner = FixtureHomebrewSpawner(mode: .cancellableWait)
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let task = Task {
        try await executor.execute(
            specification: HomebrewProcessSpecification(command: .version),
            environment: [:]
        )
    }
    try await Task.sleep(for: .milliseconds(100))
    let cancellationStartedAt = DispatchTime.now().uptimeNanoseconds
    task.cancel()

    await #expect(throws: MacOSHomebrewProcessError.cancelled) {
        try await task.value
    }
    #expect(DispatchTime.now().uptimeNanoseconds - cancellationStartedAt < 6_500_000_000)
    try expectDirectChildReaped(spawner.processIdentifier)
}

@Test("pre-cancelled execution never spawns")
func preCancelledExecutorDoesNotSpawn() async {
    let spawner = RejectingHomebrewSpawner()
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let gate = AsyncStream<Void>.makeStream()
    let task = Task {
        for await _ in gate.stream { break }
        return try await executor.execute(
            specification: HomebrewProcessSpecification(command: .version),
            environment: [:]
        )
    }
    task.cancel()
    gate.continuation.yield(())
    gate.continuation.finish()

    await #expect(throws: MacOSHomebrewProcessError.cancelled) {
        try await task.value
    }
    #expect(spawner.callCount == 0)
}

@Test("continuous output cannot starve cleanup deadline", .timeLimit(.minutes(1)))
func continuousOutputCleanupIsBounded() async throws {
    let spawner = FixtureHomebrewSpawner(mode: .continuousOutputIgnoringTermination)
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let startedAt = DispatchTime.now().uptimeNanoseconds

    do {
        _ = try await executor.execute(
            specification: HomebrewProcessSpecification(command: .version),
            environment: [:]
        )
        Issue.record("continuous-output fixture unexpectedly succeeded")
    } catch let error as MacOSHomebrewProcessError {
        #expect(error == .stdoutLimitExceeded || error == .stderrLimitExceeded)
    } catch {
        Issue.record("unexpected error: \(error)")
    }

    let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
    #expect(elapsed >= 5_000_000_000)
    #expect(elapsed < 6_500_000_000)
    try expectDirectChildReaped(spawner.processIdentifier)
}

final class FixtureHomebrewSpawner: HomebrewProcessSpawning, @unchecked Sendable {
    enum Mode: Sendable, Equatable {
        case simultaneousPipes
        case stdoutLimitPlusOne
        case stderrLimitPlusOne
        case operationOutputLimitPlusOne
        case exitedNonZero
        case timeoutWithDescendant
        case cancellableWait
        case continuousOutputIgnoringTermination
    }

    private let mode: Mode
    private let lock = NSLock()
    private var recordedProcessIdentifier: pid_t?
    private var descendantPIDFile: URL?

    init(mode: Mode) {
        self.mode = mode
    }

    var processIdentifier: pid_t {
        lock.withLock { recordedProcessIdentifier ?? -1 }
    }

    var descendantProcessIdentifier: pid_t {
        lock.withLock {
            guard let file = descendantPIDFile,
                  let text = try? String(contentsOf: file, encoding: .utf8),
                  let value = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return -1 }
            return value
        }
    }

    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) throws -> HomebrewSpawnedProcess {
        var descriptors = try HomebrewPipeDescriptors.open()
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            descriptors.closeAll()
            throw FixtureError.setupFailed
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addclose(&actions, descriptors.stdoutRead) == 0,
              posix_spawn_file_actions_addclose(&actions, descriptors.stderrRead) == 0,
              posix_spawn_file_actions_adddup2(
                  &actions,
                  descriptors.stdoutWrite,
                  STDOUT_FILENO
              ) == 0,
              posix_spawn_file_actions_adddup2(
                  &actions,
                  descriptors.stderrWrite,
                  STDERR_FILENO
              ) == 0,
              posix_spawn_file_actions_addclose(&actions, descriptors.stdoutWrite) == 0,
              posix_spawn_file_actions_addclose(&actions, descriptors.stderrWrite) == 0,
              posix_spawn_file_actions_addopen(
                  &actions,
                  STDIN_FILENO,
                  "/dev/null",
                  O_RDONLY,
                  0
              ) == 0
        else {
            descriptors.closeAll()
            throw FixtureError.setupFailed
        }

        let fixture = try fixtureCommand()
        let arguments = ["/bin/sh", "-c", fixture.script]
        var fixtureEnvironment = ["PATH=/usr/bin:/bin"]
        if let descendantPIDFile = fixture.descendantPIDFile {
            fixtureEnvironment.append("BREWMDM_DESCENDANT_PID_FILE=\(descendantPIDFile.path)")
        }
        var processIdentifier: pid_t = 0
        let spawnResult = try HomebrewSpawnAttributes.withConfigured { attributes in
            withMutableCStringArray(arguments) { argumentPointers in
                withMutableCStringArray(fixtureEnvironment) { environmentPointers in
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
            descriptors.closeAll()
            throw FixtureError.setupFailed
        }
        close(descriptors.stdoutWrite)
        descriptors.stdoutWrite = -1
        close(descriptors.stderrWrite)
        descriptors.stderrWrite = -1
        lock.withLock {
            recordedProcessIdentifier = processIdentifier
            descendantPIDFile = fixture.descendantPIDFile
        }

        if mode == .continuousOutputIgnoringTermination {
            let processGroup = processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 7) {
                _ = kill(-processGroup, SIGKILL)
            }
        }
        return HomebrewSpawnedProcess(
            processIdentifier: processIdentifier,
            stdoutRead: descriptors.stdoutRead,
            stderrRead: descriptors.stderrRead
        )
    }

    private func fixtureCommand() throws -> (script: String, descendantPIDFile: URL?) {
        switch mode {
        case .simultaneousPipes:
            return (
                "(head -c 32768 /dev/zero) & (head -c 32768 /dev/zero >&2) & wait",
                nil
            )
        case .stdoutLimitPlusOne:
            return ("head -c 65537 /dev/zero", nil)
        case .stderrLimitPlusOne:
            return ("head -c 65537 /dev/zero >&2", nil)
        case .operationOutputLimitPlusOne:
            return ("head -c \(OperationOutputLimitsV1.totalBytes + 1) /dev/zero", nil)
        case .exitedNonZero:
            return ("printf 'warning\\n' >&2; exit 2", nil)
        case .timeoutWithDescendant:
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("brewmdm-descendant-\(UUID().uuidString)")
            return (
                "trap '' TERM; /bin/sh -c \"trap '' TERM; while :; do sleep 1; done\" & "
                    + "echo $! > \"$BREWMDM_DESCENDANT_PID_FILE\"; while :; do sleep 1; done",
                file
            )
        case .cancellableWait:
            return ("exec /bin/sleep 60", nil)
        case .continuousOutputIgnoringTermination:
            return (
                "trap '' TERM; /bin/sh -c \"trap '' TERM; exec yes stdout\" & "
                    + "/bin/sh -c \"trap '' TERM; exec yes stderr >&2\" & wait",
                nil
            )
        }
    }

    private func withMutableCStringArray<Result>(
        _ strings: [String],
        body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Result
    ) -> Result {
        let pointers = strings.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        var terminated = pointers + [nil]
        return terminated.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }

    private enum FixtureError: Error {
        case setupFailed
    }
}

private final class RejectingHomebrewSpawner: HomebrewProcessSpawning, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var callCount: Int { lock.withLock { calls } }

    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) throws -> HomebrewSpawnedProcess {
        lock.withLock { calls += 1 }
        throw MacOSHomebrewProcessError.launchFailed
    }
}

private func expectDirectChildReaped(_ processIdentifier: pid_t) throws {
    var status: Int32 = 0
    errno = 0
    #expect(waitpid(processIdentifier, &status, WNOHANG) == -1)
    #expect(errno == ECHILD)
}

private func expectProcessGone(_ processIdentifier: pid_t) async throws {
    guard processIdentifier > 0 else {
        Issue.record("fixture did not record descendant PID")
        return
    }
    for _ in 0..<100 {
        errno = 0
        if kill(processIdentifier, 0) == -1, errno == ESRCH { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("descendant process remained after process-group kill")
}
