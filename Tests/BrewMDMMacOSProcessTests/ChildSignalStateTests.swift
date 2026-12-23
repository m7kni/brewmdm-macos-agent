import BrewMDMManagedScript
import Darwin
import Foundation
import Testing
@testable import BrewMDMMacOSProcess

/// Prints 143 when SIGTERM stops a program that the shell starts. Where the signal is blocked or
/// ignored, sleep ends by itself and it prints 0.
private let stopProbe = "/bin/sleep 5 & kill $!; wait $!; echo $?"
private let stopped = "143\n"

@Test("a brew child can be stopped when it is spawned on the daemon's own kind of thread")
func homebrewChildStartsWithSIGTERMDeliverable() async throws {
    let executor = POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: "/bin/sh"))

    let output = try await executor.execute(
        specification: HomebrewProcessSpecification(testArguments: ["-c", stopProbe]), environment: [:]
    )

    #expect(String(data: output, encoding: .utf8) == stopped)
}

@Test("a brew child can be stopped whatever the spawning thread blocks and the parent ignores")
func homebrewChildStartsWithSIGTERMDeliverableWhateverTheParentHas() throws {
    var blocked = sigset_t()
    sigemptyset(&blocked)
    sigaddset(&blocked, SIGTERM)
    var before = sigset_t()
    try #require(pthread_sigmask(SIG_BLOCK, &blocked, &before) == 0)
    // The daemon ignores SIGTERM so that it can take it from a dispatch source.
    let handler = signal(SIGTERM, SIG_IGN)
    let spawn = Result {
        try FixedHomebrewProcessSpawner(executablePath: "/bin/sh").spawnHomebrew(
            specification: HomebrewProcessSpecification(testArguments: ["-c", stopProbe]), environment: [:]
        )
    }
    _ = signal(SIGTERM, handler)
    #expect(pthread_sigmask(SIG_SETMASK, &before, nil) == 0)

    let child = try spawn.get()
    defer { _ = close(child.stderrRead) }
    // The child is reaped before a failed read is thrown.
    let output = Result { try FileHandle(fileDescriptor: child.stdoutRead, closeOnDealloc: true).readToEnd() ?? Data() }
    var status: Int32 = 0
    #expect(waitpid(child.processIdentifier, &status, 0) == child.processIdentifier)

    #expect(String(data: try output.get(), encoding: .utf8) == stopped)
}

@Test("a managed script child can be stopped")
func managedScriptChildStartsWithSIGTERMDeliverable() async {
    let execution = await ManagedScriptProcess.run(
        ManagedScriptLaunch(
            executablePath: "/bin/sh", arguments: ["-c", stopProbe], environment: [:],
            workingDirectory: "/private/tmp", serviceAccount: .init(userID: getuid(), groupID: getgid())
        ),
        bounds: .init(outputBytes: 4096, timeoutMilliseconds: 20_000)
    )

    #expect(execution.outcome == .exited(status: 0))
    #expect(execution.standardOutput.text == stopped)
}
