import Darwin
import Foundation
import Testing
@testable import BrewMDMCLI
@testable import BrewMDMShellProbe
@testable import BrewMDMXPC

/// macos-agent #666: Homebrew's standard shell setup can put the native
/// `brew` first, so doctor asks a fresh login shell where `brew` resolves.
@Suite("doctor brew lookup order")
struct BrewMDMBrewResolutionTests {
    static let classifications: [(String, BrewMDMBrewResolution)] = [
        ("brew is /opt/brewmdm/bin/brew\n", BrewMDMBrewResolution.managed),
        ("brew is a shell function from /etc/zshenv\n", BrewMDMBrewResolution.managed),
        ("brew is a shell function\n", BrewMDMBrewResolution.managed),
        ("banner\nbrew is /opt/brewmdm/bin/brew\n", BrewMDMBrewResolution.managed),
        ("brew is a function\nbrew ()\n{\n    /opt/brewmdm/bin/brew \"$@\"\n}\n", BrewMDMBrewResolution.managed),
        ("brew is /opt/homebrew/bin/brew\n", BrewMDMBrewResolution.bypassed),
        ("brew is a shell function from /Users/someone/.zshrc\n", BrewMDMBrewResolution.bypassed),
        ("brew is an alias for something\n", BrewMDMBrewResolution.bypassed),
        ("brew is a function\nbrew ()\n{\n    echo other\n}\n", BrewMDMBrewResolution.bypassed),
        ("brew not found\n", BrewMDMBrewResolution.untested),
        ("", BrewMDMBrewResolution.untested),
    ]

    @Test("type output is classified as managed, bypassed or untested", arguments: BrewMDMBrewResolutionTests.classifications)
    func classifiesTypeOutput(output: String, expected: BrewMDMBrewResolution) {
        #expect(BrewMDMBrewResolutionProbe.classify(output) == expected)
    }

    @Test("the probe reads a fresh login shell and refuses shells it cannot interpret")
    func probeRunsTheShell() throws {
        let scratch = try BrewResolutionScratch()
        let managed = try scratch.shell(named: "zsh", body: "echo 'brew is /opt/brewmdm/bin/brew'")
        let bypassed = try scratch.shell(named: "bash", body: "echo 'brew is /opt/homebrew/bin/brew'")
        let unsupported = try scratch.shell(named: "fish", body: "echo 'brew is /opt/brewmdm/bin/brew'")

        #expect(BrewMDMBrewResolutionProbe(shellPath: managed).resolve() == .managed)
        #expect(BrewMDMBrewResolutionProbe(shellPath: bypassed).resolve() == .bypassed)
        #expect(BrewMDMBrewResolutionProbe(shellPath: unsupported).resolve() == .untested)
        #expect(BrewMDMBrewResolutionProbe(shellPath: nil).resolve() == .untested)
        #expect(BrewMDMBrewResolutionProbe(
            shellPath: scratch.url.appendingPathComponent("absent/zsh").path
        ).resolve() == .untested)
    }

    @Test("a shell that never answers is stopped and reported as not tested")
    func probeTimesOut() throws {
        let scratch = try BrewResolutionScratch()
        let hanging = try scratch.shell(named: "zsh", body: "exec /bin/sleep 30")

        #expect(BrewMDMBrewResolutionProbe(shellPath: hanging, timeout: .milliseconds(500)).resolve() == .untested)
    }

    @Test("doctor fails when the shell bypasses the managed command and notes an unreadable shell")
    func doctorReportsTheResolution() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: nil
        )
        let bypassed = await BrewMDMDoctorCLI(
            client: ResolutionStatusClient(snapshot),
            isExecutable: { _ in true },
            brewResolution: { .bypassed }
        ).run()
        #expect(bypassed.exitStatus == 1)
        #expect(bypassed.standardOutput.contains("FAIL brew-resolves-to-managed-command:"))
        #expect(bypassed.standardOutput.contains("PASS path-shim-intact:"))

        let managed = await BrewMDMDoctorCLI(
            client: ResolutionStatusClient(snapshot),
            isExecutable: { _ in true },
            brewResolution: { .managed }
        ).run()
        #expect(managed.exitStatus == 0)
        #expect(managed.standardOutput.contains("PASS brew-resolves-to-managed-command:"))

        let untested = await BrewMDMDoctorCLI(
            client: ResolutionStatusClient(snapshot),
            isExecutable: { _ in true },
            brewResolution: { .untested }
        ).run()
        #expect(untested.exitStatus == 0)
        #expect(untested.standardOutput.contains("NOTE brew-resolves-to-managed-command: not tested"))
        #expect(!untested.standardOutput.contains("PASS brew-resolves-to-managed-command"))
    }
}

private struct ResolutionStatusClient: BrewMDMDaemonStatusRequesting {
    let snapshot: BrewMDMDaemonStatusSnapshot

    init(_ snapshot: BrewMDMDaemonStatusSnapshot) { self.snapshot = snapshot }

    func status() async throws -> BrewMDMDaemonStatusSnapshot { snapshot }
}

private final class BrewResolutionScratch {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("brewmdm-resolution-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// A stand-in login shell: the probe only reads its standard output.
    func shell(named name: String, body: String) throws -> String {
        let directory = url.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let target = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: target)
        guard chmod(target.path, 0o755) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return target.path
    }
}
