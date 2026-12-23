import BrewMDMMacOSProcess
import BrewMDMXPC
import Darwin
import Foundation
import Testing
@testable import BrewMDMDaemon

/// macos-agent #440: the daemon turns a forwarded request into one fixed
/// containment argv and reads back only the executor's closed outcome line.
@Suite("daemon local Homebrew runner")
struct BrewMDMDaemonLocalHomebrewRunnerTests {
    @Test("each request maps to one fixed containment argv")
    func argumentsAreFixed() throws {
        let update = try #require(BrewMDMLocalHomebrewRequest(action: .update))
        let upgradeAll = try #require(BrewMDMLocalHomebrewRequest(action: .upgradeAll))
        let upgrade = try #require(BrewMDMLocalHomebrewRequest(action: .upgrade, operand: "fixture-tool"))
        let uninstall = try #require(BrewMDMLocalHomebrewRequest(action: .uninstall, operand: "fixture-app", cask: true))

        #expect(BrewMDMDaemonLocalHomebrewRunner.arguments(for: update) == ["update"])
        #expect(BrewMDMDaemonLocalHomebrewRunner.arguments(for: upgradeAll) == ["upgrade"])
        #expect(BrewMDMDaemonLocalHomebrewRunner.arguments(for: upgrade) == ["upgrade", "formula", "homebrew/core/fixture-tool"])
        #expect(BrewMDMDaemonLocalHomebrewRunner.arguments(for: uninstall) == ["uninstall", "cask", "homebrew/cask/fixture-app"])
    }

    @Test("the executor's outcome line maps to the user's closed outcome")
    func outcomeMapping() {
        func outcome(_ text: String, _ status: Int32 = 0) -> BrewMDMLocalHomebrewOutcome {
            BrewMDMDaemonLocalHomebrewRunner.outcome(standardOutput: Data(text.utf8), exitStatus: status)
        }
        #expect(outcome("executed-contained\n") == .succeeded)
        #expect(outcome("executed-with-admitted-divergence\n") == .succeeded)
        #expect(outcome("target-denied\n", 1) == .refusedByPolicy)
        #expect(outcome("predicted-member-denied\n", 1) == .refusedByPolicy)
        #expect(outcome("fleet-local-homebrew-writes-denied\n", EXIT_FAILURE) == .refusedByFleetLocalWritesPolicy)
        #expect(outcome("fleet-local-homebrew-writes-denied\n", EXIT_SUCCESS) == .failed)
        #expect(outcome("policy-unavailable-or-corrupt\n", 1) == .policyUnavailable)
        #expect(outcome("formula-already-current\n", EXIT_SUCCESS) == .alreadyCurrent)
        #expect(outcome("formula-not-installed\n", EXIT_FAILURE) == .notInstalled)
        #expect(outcome("package-mirror-refused\n", EXIT_FAILURE) == .refusedByPackageMirror)
        // A local answer with the wrong status is not believed.
        #expect(outcome("formula-already-current\n", EXIT_FAILURE) == .failed)
        #expect(outcome("formula-not-installed\n", EXIT_SUCCESS) == .failed)
        for failed in ["execution-failed-contained", "containment-breach", "containment-unknown", "pre-state-changed"] {
            #expect(outcome(failed + "\n", 1) == .failed)
        }
        // A pending report prints an outcome that may be an earlier change's:
        // never a success, whatever the line says.
        #expect(outcome("executed-contained\n", EX_TEMPFAIL) == .recordingPending)
        #expect(outcome("executed-with-admitted-divergence\n", EX_TEMPFAIL) == .recordingPending)
        #expect(outcome("target-denied\n", EX_TEMPFAIL) == .recordingPending)
        #expect(outcome("", EX_UNAVAILABLE) == .unavailable)
        #expect(outcome("", EX_TEMPFAIL) == .busy)
        #expect(outcome("Error: native output\n", 1) == .failed)
    }

    @Test("a fixture executor receives only the fixed argv, and its outcome line decides the reply")
    func fixtureExecutorReceivesFixedArguments() async throws {
        let fixture = try RunnerFixture(body: """
            printf '%s\\n' "$@" > "$FIXTURE_DIR/arguments"
            printf 'target-denied\\n'
            exit 1
            """)
        defer { fixture.remove() }
        let request = try #require(BrewMDMLocalHomebrewRequest(action: .install, operand: "fixture-tool"))

        let outcome = await BrewMDMDaemonLocalHomebrewRunner(testExecutablePath: fixture.executable).run(request)

        #expect(outcome == .refusedByPolicy)
        #expect(try String(contentsOfFile: fixture.directory + "/arguments", encoding: .utf8)
            == "install\nformula\nhomebrew/core/fixture-tool\n")
    }

    @Test("a second request while one runs is refused as busy, not queued")
    func secondRequestIsBusy() async throws {
        let fixture = try RunnerFixture(body: """
            : > "$FIXTURE_DIR/started"
            attempts=0
            while [ ! -e "$FIXTURE_DIR/release" ] && [ "$attempts" -lt 200 ]; do
                sleep 0.05
                attempts=$((attempts + 1))
            done
            printf 'executed-contained\\n'
            """)
        defer { fixture.remove() }
        let runner = BrewMDMDaemonLocalHomebrewRunner(testExecutablePath: fixture.executable)
        let update = try #require(BrewMDMLocalHomebrewRequest(action: .update))

        let first = Task { await runner.run(update) }
        var waited = 0
        while !FileManager.default.fileExists(atPath: fixture.directory + "/started"), waited < 200 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
        #expect(FileManager.default.fileExists(atPath: fixture.directory + "/started"))
        #expect(await runner.run(update) == .busy)
        FileManager.default.createFile(atPath: fixture.directory + "/release", contents: Data())
        #expect(await first.value == .succeeded)
        #expect(await runner.run(update) == .succeeded)
    }

    @Test("a missing executor is reported as unavailable")
    func missingExecutorIsUnavailable() async throws {
        let request = try #require(BrewMDMLocalHomebrewRequest(action: .update))
        let path = NSTemporaryDirectory() + UUID().uuidString + "/absent"
        #expect(await BrewMDMDaemonLocalHomebrewRunner(testExecutablePath: path).run(request) == .unavailable)
    }
}

@Suite("managed local Homebrew read runner")
struct BrewMDMDaemonLocalHomebrewReaderTests {
    @Test("the reader passes the validated argv and returns its output, or a closed failure")
    func answersReads() async throws {
        let read = try #require(BrewMDMLocalHomebrewRead(verb: .outdated, operands: ["--quiet"]))
        let answering = BrewMDMDaemonLocalHomebrewReader { arguments in
            HomebrewLocalReadOutput(stdout: Data(arguments.joined(separator: " ").utf8), exitStatus: 1)
        }
        #expect(await answering.read(read) == .answered(output: Data("outdated --quiet".utf8), exitStatus: 1))
        let failing = BrewMDMDaemonLocalHomebrewReader { _ in throw MacOSHomebrewProcessError.timedOut }
        #expect(await failing.read(read) == .refused(.failed))
    }
}

/// A temporary shell executable. The directory is baked into the script, since
/// the runner passes no environment of its own choosing.
private struct RunnerFixture {
    let directory: String
    let executable: String

    init(body: String) throws {
        directory = NSTemporaryDirectory() + "brewmdm-local-runner-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        executable = directory + "/brewmdm-containment"
        let script = "#!/bin/sh\nFIXTURE_DIR='\(directory)'\n" + body + "\n"
        try Data(script.utf8).write(to: URL(fileURLWithPath: executable))
        guard chmod(executable, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: directory)
    }
}
