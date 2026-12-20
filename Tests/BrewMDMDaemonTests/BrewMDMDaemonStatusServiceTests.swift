import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon diagnostics log excerpt")
struct BrewMDMDaemonStatusServiceTests {
    private static let limit = BrewMDMDaemonDiagnosticsLogLimits.maximumExcerptUTF8Bytes

    @Test("the level is the most verbose live component floor, and info without a live document")
    func levelGating() {
        func level(_ daemon: AgentDiagnosticsLevelV1, _ containment: AgentDiagnosticsLevelV1, _ root: AgentDiagnosticsLevelV1, now: UInt64 = 150) -> BrewMDMDaemonDiagnosticsLevel {
            let configuration = AgentDiagnosticsConfigurationV1(
                schemaId: AgentDiagnosticsConfigurationV1Constants.schemaId,
                protocolVersion: AgentDiagnosticsConfigurationV1Constants.protocolVersion,
                levels: AgentDiagnosticsLevelsV1(daemon: daemon, containment: containment, rootHelper: root),
                issuedAt: 100,
                expiresAt: 200
            )
            return reader(levelSource: { _ in configuration }, now: now).currentLevel()
        }
        #expect(level(.error, .error, .error) == .error)
        #expect(level(.error, .info, .error) == .info)
        #expect(level(.error, .error, .debug) == .debug)
        #expect(level(.debug, .info, .error) == .debug)
        // An expired document falls back to the quiet default instead of keeping a debug floor alive.
        #expect(level(.debug, .debug, .debug, now: 200) == .info)
        #expect(reader(levelSource: { _ in nil }).currentLevel() == .info)
    }

    @Test("the level selects the log filter and nothing else changes")
    func argumentsFollowLevel() {
        let base = [
            "show", "--predicate", "subsystem == \"uk.brewmdm.test\"",
            "--last", "24h", "--style", "compact",
        ]
        #expect(BrewMDMDaemonDiagnosticsLogReader.arguments(level: .error, subsystem: "uk.brewmdm.test") == base)
        #expect(BrewMDMDaemonDiagnosticsLogReader.arguments(level: .info, subsystem: "uk.brewmdm.test") == base + ["--info"])
        #expect(BrewMDMDaemonDiagnosticsLogReader.arguments(level: .debug, subsystem: "uk.brewmdm.test") == base + ["--debug"])
    }

    @Test("the daemon reads with its own bounds, in the level's mode, and sends only redacted lines")
    func excerptIsBoundedAndRedacted() throws {
        let runner = RecordingLogRunner(
            output: Data(
                """
                2026-08-25 event=policy-converged secret=token user=alice
                2026-08-25 free text
                2026-08-25 event=daemon-started protocol-revision=abc
                """.utf8)
        )
        let excerpt = try #require(
            reader(
                levelSource: { _ in debugConfiguration() },
                runner: runner
            ).diagnosticsLog()
        )
        #expect(excerpt.level == .debug)
        #expect(excerpt.text == "event=policy-converged\nevent=daemon-started protocol-revision=abc")
        let call = try #require(runner.calls.first)
        #expect(call.arguments.contains("--debug"))
        #expect(call.maximumBytes == Self.limit)
        #expect(call.timeout == BrewMDMDaemonDiagnosticsLogLimits.maximumReadSeconds)
    }

    @Test("device diagnostics keep local Homebrew command attribution without operands or output")
    func localHomebrewAttributionInDiagnostics() throws {
        let runner = RecordingLogRunner(output: Data("""
            event=containment-terminal disposition=executed-contained local-command=update
            event=containment-terminal disposition=completed local-command=upgrade-all
            event=containment-terminal stage=admission disposition=denied local-command=install target=fixture-tool
            event=containment-terminal disposition=failed local-command=fixture-tool stdout=fixture-output
            event=containment-terminal disposition=failed local-command=--fixture-flag
            event=operation-terminal disposition=succeeded local-command=update
            """.utf8))
        let excerpt = try #require(reader(runner: runner).diagnosticsLog())
        let expected = """
            event=containment-terminal disposition=executed-contained local-command=update
            event=containment-terminal disposition=completed local-command=upgrade-all
            event=containment-terminal stage=admission disposition=denied local-command=install
            event=containment-terminal disposition=failed
            event=containment-terminal disposition=failed
            event=operation-terminal disposition=succeeded
            """
        #expect(excerpt.text == expected, "Local Homebrew command attribution missing or unmasked in device diagnostics")
    }

    @Test("a runner that overshoots the byte bound still cannot produce an oversize excerpt")
    func overshootIsCapped() throws {
        let runner = RecordingLogRunner(
            output: Data(String(repeating: "event=daemon-started\n", count: 20_000).utf8)
        )
        let excerpt = try #require(reader(runner: runner).diagnosticsLog())
        #expect(excerpt.text.utf8.count <= Self.limit)
        #expect(!excerpt.text.isEmpty)
    }

    @Test("a failed read is an empty excerpt at the live level")
    func failedReadIsEmpty() throws {
        let excerpt = try #require(
            reader(levelSource: { _ in debugConfiguration() }, runner: RecordingLogRunner(output: nil))
                .diagnosticsLog()
        )
        #expect(excerpt.level == .debug)
        #expect(excerpt.text.isEmpty)
    }

    /// A synchronous wrapper: `DispatchSemaphore.wait` is unavailable directly inside an async test body.
    private static func waitForSignal(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + 30) == .success
    }

    @Test("a second request while a read is running is refused, not queued")
    func oneReadAtATime() async throws {
        let gate = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let runner = RecordingLogRunner(output: Data("event=daemon-started".utf8)) {
            started.signal()
            gate.wait()
        }
        let subject = reader(runner: runner)
        let first = Task.detached { subject.diagnosticsLog() }
        #expect(Self.waitForSignal(started), "the first read never reached the runner")
        #expect(subject.diagnosticsLog() == nil)
        gate.signal()
        #expect(await first.value?.text == "event=daemon-started")
        #expect(subject.diagnosticsLog() != nil)
        #expect(runner.calls.count == 2)
    }

    @Test("the process runner stops at the byte bound")
    func processRunnerStopsAtByteBound() throws {
        let started = Date()
        let data = try #require(
            BrewMDMDaemonLogProcessRunner(testExecutablePath: "/usr/bin/yes")
                .run(arguments: ["event=daemon-started"], maximumBytes: 4_096, timeout: 30)
        )
        #expect(data.count == 4_096)
        #expect(Date().timeIntervalSince(started) < 15)
    }

    @Test("the process runner stops at the time bound")
    func processRunnerStopsAtTimeBound() throws {
        let started = Date()
        let data = try #require(
            BrewMDMDaemonLogProcessRunner(testExecutablePath: "/bin/sleep")
                .run(arguments: ["60"], maximumBytes: 4_096, timeout: 1)
        )
        #expect(data.isEmpty)
        #expect(Date().timeIntervalSince(started) < 15)
    }

    @Test("the process runner returns a normal exit's output and treats a failure as no output")
    func processRunnerExitHandling() {
        #expect(
            BrewMDMDaemonLogProcessRunner(testExecutablePath: "/bin/echo")
                .run(arguments: ["event=daemon-started"], maximumBytes: 4_096, timeout: 10)
                == Data("event=daemon-started\n".utf8)
        )
        #expect(
            BrewMDMDaemonLogProcessRunner(testExecutablePath: "/usr/bin/false")
                .run(arguments: [], maximumBytes: 4_096, timeout: 10) == nil
        )
        #expect(
            BrewMDMDaemonLogProcessRunner(testExecutablePath: "/nonexistent/brewmdm-test")
                .run(arguments: [], maximumBytes: 4_096, timeout: 10) == nil
        )
    }
}

private func debugConfiguration() -> AgentDiagnosticsConfigurationV1 {
    AgentDiagnosticsConfigurationV1(
        schemaId: AgentDiagnosticsConfigurationV1Constants.schemaId,
        protocolVersion: AgentDiagnosticsConfigurationV1Constants.protocolVersion,
        levels: AgentDiagnosticsLevelsV1(daemon: .debug, containment: .error, rootHelper: .info),
        issuedAt: 100,
        expiresAt: 200
    )
}

private func reader(
    levelSource: @escaping @Sendable (UInt64) -> AgentDiagnosticsConfigurationV1? = { _ in nil },
    runner: any BrewMDMDaemonLogCommandRunning = RecordingLogRunner(output: nil),
    now: UInt64 = 150
) -> BrewMDMDaemonDiagnosticsLogReader {
    BrewMDMDaemonDiagnosticsLogReader(
        levelSource: levelSource,
        runner: runner,
        subsystem: "uk.brewmdm.test",
        now: { now }
    )
}

private final class RecordingLogRunner: BrewMDMDaemonLogCommandRunning, @unchecked Sendable {
    struct Call: Sendable {
        let arguments: [String]
        let maximumBytes: Int
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private let output: Data?
    private let beforeReturn: @Sendable () -> Void

    init(output: Data?, beforeReturn: @escaping @Sendable () -> Void = {}) {
        self.output = output
        self.beforeReturn = beforeReturn
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(arguments: [String], maximumBytes: Int, timeout: TimeInterval) -> Data? {
        lock.lock()
        recorded.append(Call(arguments: arguments, maximumBytes: maximumBytes, timeout: timeout))
        let isFirst = recorded.count == 1
        lock.unlock()
        if isFirst { beforeReturn() }
        return output
    }
}
