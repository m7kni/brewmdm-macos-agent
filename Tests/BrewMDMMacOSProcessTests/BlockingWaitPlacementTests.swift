import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Test("more brew waits than cores leave the cooperative pool answering")
func brewWaitsLeaveTheCooperativePoolFree() async {
    // Only these commands may occupy the pool under test. Other tests in this
    // target wait synchronously for children to exit, including the TERM grace.
    await #expect(processExitsWith: .success) {
        await checkBrewWaitPlacement()
    }
}

private func checkBrewWaitPlacement() async {
    let runs = ProcessInfo.processInfo.activeProcessorCount + 2
    let spawner = HeldSpawner()
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let commands = (0 ..< runs).map { _ in
        Task.detached(priority: .medium) {
            _ = await executor.executeReadOnlyCommand(
                specification: HomebrewProcessSpecification(command: .version), environment: [:]
            )
        }
    }

    // Its own thread watches. A dispatch queue would not do: blocked pool threads can hold back its work too,
    // and the watch would then begin only once the waits are over.
    let (entered, answered): (Int, Bool) = await withCheckedContinuation { continuation in
        Thread.detachNewThread {
            let limit = DispatchTime.now() + 3
            var entered = 0
            while entered < runs, spawner.entered.wait(timeout: limit) == .success {
                entered += 1
            }
            let answer = DispatchSemaphore(value: 0)
            Task.detached(priority: .medium) { answer.signal() }
            let answered = answer.wait(timeout: .now() + 10) == .success
            for _ in 0 ..< runs { spawner.release.signal() }
            continuation.resume(returning: (entered, answered))
        }
    }
    for command in commands { await command.value }

    #expect(entered == runs)
    #expect(answered)
}

/// Holds each spawn, as a child that has not finished holds its wait, and starts nothing.
private final class HeldSpawner: HomebrewProcessSpawning {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    func spawnHomebrew(
        specification _: HomebrewProcessSpecification, environment _: [String: String]
    ) throws -> HomebrewSpawnedProcess {
        entered.signal()
        _ = release.wait(timeout: .now() + 30)
        throw MacOSHomebrewProcessError.launchFailed
    }
}
