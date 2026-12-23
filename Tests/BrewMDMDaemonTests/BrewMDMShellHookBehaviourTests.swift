import BrewMDMManagedScript
import Darwin
import Foundation
import Testing
@testable import BrewMDMDaemon

@Suite("BrewMDM managed brew shell hook behaviour")
struct BrewMDMShellHookBehaviourTests {
    private func lifecycle(
        _ root: ShellHookRootFixture,
        collision: BrewCommandPathShimCollision = .absent
    ) throws -> BrewCommandPathShimLifecycle {
        try BrewCommandPathShimLifecycle(
            probe: ShellHookFixedCollisionProbe(result: collision),
            files: root.fileSystem()
        )
    }

    @Test("a foreign zshenv is never replaced and the shim stays active")
    func foreignZshenvIsPreserved() throws {
        let root = try ShellHookRootFixture()
        let foreign = Data("export EDITOR=vi\n".utf8)
        try root.write("private/etc/zshenv", foreign, mode: 0o644)
        var failures: [BrewCommandPathShimFailure] = []

        let status = try lifecycle(root).reconcile { failures.append($0) }

        #expect(status == .available)
        #expect(failures == [.shellHookUnavailable])
        #expect(try root.read("private/etc/zshenv") == foreign)
        #expect(root.exists("private/etc/paths.d/00-brewmdm"))
    }

    @Test("reconciling again rewrites the managed hook in place")
    func managedHookIsRewritten() throws {
        let root = try ShellHookRootFixture()
        try root.write(
            "private/etc/zshenv",
            Data((BrewCommandShellHook.markerLine + "\n# an older body\n").utf8),
            mode: 0o644
        )
        var failures: [BrewCommandPathShimFailure] = []

        _ = try lifecycle(root).reconcile { failures.append($0) }

        #expect(failures.isEmpty)
        #expect(try root.read("private/etc/zshenv") == BrewCommandShellHook.bytes)
    }

    @Test("uninstall removes the managed hook and leaves a foreign file alone")
    func uninstallRemovesOnlyTheManagedHook() throws {
        let managed = try ShellHookRootFixture()
        let shim = try lifecycle(managed)
        _ = try shim.reconcile()
        #expect(managed.exists("private/etc/zshenv"))
        try shim.uninstallToTombstone()
        #expect(!managed.exists("private/etc/zshenv"))
        #expect(!managed.exists("private/etc/paths.d/00-brewmdm"))

        let foreign = try ShellHookRootFixture()
        let foreignBytes = Data("export EDITOR=vi\n".utf8)
        try foreign.write("private/etc/zshenv", foreignBytes, mode: 0o644)
        let foreignShim = try lifecycle(foreign)
        _ = try foreignShim.reconcile()
        try foreignShim.uninstallToTombstone()
        #expect(try foreign.read("private/etc/zshenv") == foreignBytes)
    }

    @Test("a detected external manager removes a hook installed earlier")
    func collisionRemovesTheHook() throws {
        let root = try ShellHookRootFixture()
        _ = try lifecycle(root).reconcile()
        #expect(root.exists("private/etc/zshenv"))

        let status = try lifecycle(root, collision: .externalManagerPresent).reconcile()

        #expect(status == .externalManagerPresent)
        #expect(!root.exists("private/etc/zshenv"))
        #expect(!root.exists("private/etc/paths.d/00-brewmdm"))
    }

    @Test("a managed hook keeps the uninstall from reading as finished")
    func managedHookIsNotInactive() throws {
        let managed = try ShellHookRootFixture()
        try managed.write("private/etc/zshenv", BrewCommandShellHook.bytes, mode: 0o644)
        #expect(try managed.fileSystem().isInactiveAfterUninstall() == false)

        let foreign = try ShellHookRootFixture()
        try foreign.write("private/etc/zshenv", Data("export EDITOR=vi\n".utf8), mode: 0o644)
        #expect(try foreign.fileSystem().isInactiveAfterUninstall())
    }

    @Test("the hook runs the launcher in an interactive zsh even when native brew comes first on PATH")
    func hookBeatsPathOrder() throws {
        let scratch = try ShellHookScratchDirectory()
        let launcher = try scratch.script("launcher", body: "echo MANAGED:$1")
        _ = try scratch.script("native/brew", body: "echo NATIVE:$1")
        let hook = try scratch.file("hook.zsh", BrewCommandShellHook.bytes(launcher: launcher.path))
        let script = "source '\(hook.path)'; PATH='\(scratch.url.path)/native':$PATH; brew go"

        #expect(try scratch.runZsh(script, interactive: true) == "MANAGED:go\n")
        // A non-interactive shell never defines the function.
        #expect(try scratch.runZsh(script, interactive: false) == "NATIVE:go\n")
    }

    @Test("the hook falls through to PATH lookup when the launcher is not executable")
    func hookFailsOpenWithoutLauncher() throws {
        let scratch = try ShellHookScratchDirectory()
        _ = try scratch.script("native/brew", body: "echo NATIVE:$1")
        let missing = scratch.url.appendingPathComponent("absent-launcher").path
        let hook = try scratch.file("hook.zsh", BrewCommandShellHook.bytes(launcher: missing))
        let script = "source '\(hook.path)'; PATH='\(scratch.url.path)/native':$PATH; brew go"

        #expect(try scratch.runZsh(script, interactive: true) == "NATIVE:go\n")
    }
}

private struct ShellHookFixedCollisionProbe: BrewCommandPathShimProbe {
    let result: BrewCommandPathShimCollision
    func collision() throws -> BrewCommandPathShimCollision { result }
}

private final class ShellHookScratchDirectory {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("brewmdm-hook-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func file(_ name: String, _ bytes: Data) throws -> URL {
        let target = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try bytes.write(to: target)
        return target
    }

    @discardableResult
    func script(_ name: String, body: String) throws -> URL {
        let target = try file(name, Data("#!/bin/sh\n\(body)\n".utf8))
        guard chmod(target.path, 0o755) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return target
    }

    func runZsh(_ script: String, interactive: Bool) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = (interactive ? ["-f", "-i"] : ["-f"]) + ["-c", script]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": url.path]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(bytes: data, encoding: .utf8) ?? ""
    }
}
