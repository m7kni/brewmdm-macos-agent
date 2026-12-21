import Darwin
import Foundation
import Testing
@testable import BrewMDMDaemon

@Suite("BrewMDM managed brew shell hook reconciliation")
struct BrewMDMShellHookReconcileTests {
    @Test("an activated shim defines the managed brew command for interactive zsh")
    func activatedShimWritesTheZshHook() throws {
        let root = try ShellHookRootFixture()
        let status = try BrewCommandPathShimLifecycle(
            probe: ShellHookAbsentCollisionProbe(),
            files: root.fileSystem()
        ).reconcile()

        #expect(status == .available)
        #expect(try root.read("private/etc/paths.d/00-brewmdm") == Data("/opt/brewmdm/bin\n/opt/homebrew/bin\n".utf8))
        let hookBytes = try root.read("private/etc/zshenv")
        let hook = String(bytes: hookBytes, encoding: .utf8) ?? ""
        #expect(hook.hasPrefix("# BrewMDM-managed: brew command v1\n"))
        #expect(hook.contains("[[ -o interactive ]]"))
        #expect(hook.contains("brew() {"))
        #expect(hook.contains("/opt/brewmdm/bin/brew"))
        #expect(try root.mode("private/etc/zshenv") == 0o644)
    }
}

struct ShellHookAbsentCollisionProbe: BrewCommandPathShimProbe {
    func collision() throws -> BrewCommandPathShimCollision { .absent }
}

/// A temporary stand-in for the system root, owned by the test user so the
/// real descriptor-relative filesystem implementation runs unchanged.
final class ShellHookRootFixture {
    let root: URL

    init() throws {
        var template = Array("/tmp/brewmdm-shell-hook.XXXXXX".utf8CString)
        let createdPath = template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let created = mkdtemp(buffer.baseAddress) else { return nil }
            return String(cString: created)
        }
        guard let createdPath else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        root = URL(fileURLWithPath: createdPath, isDirectory: true)
        guard chown(root.path, getuid(), getgid()) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        for relative in [
            "Library",
            "Library/Application Support",
            "Library/Application Support/BrewMDM",
            "private",
            "private/etc",
            "private/etc/paths.d",
            "private/var",
            "private/var/db",
            "private/var/run",
        ] {
            let url = root.appendingPathComponent(relative, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            let mode: mode_t = relative == "private/var/run" ? 0o775 : 0o755
            guard chown(url.path, getuid(), getgid()) == 0, chmod(url.path, mode) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        }
        try write(
            "Library/Application Support/BrewMDM/brew-command-launcher",
            Data("#!/bin/sh\nexec /opt/homebrew/bin/brew \"$@\"\n".utf8),
            mode: 0o755
        )
        try write(
            "Library/Application Support/BrewMDM/brewmdm-command-observer",
            Data("observer".utf8),
            mode: 0o755
        )
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func fileSystem() throws -> DarwinBrewCommandPathShimFileSystem {
        try DarwinBrewCommandPathShimFileSystem(
            root: root,
            expectedUserID: getuid(),
            expectedGroupID: getgid(),
            runtimeUserID: getuid(),
            runtimeGroupID: getgid(),
            legacyRuntimeParentGroupID: getgid()
        )
    }

    func write(_ relative: String, _ bytes: Data, mode: mode_t) throws {
        let url = root.appendingPathComponent(relative)
        try bytes.write(to: url)
        guard chmod(url.path, mode) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func read(_ relative: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(relative))
    }

    func exists(_ relative: String) -> Bool {
        var value = stat()
        return lstat(root.appendingPathComponent(relative).path, &value) == 0
    }

    func mode(_ relative: String) throws -> mode_t {
        var value = stat()
        guard lstat(root.appendingPathComponent(relative).path, &value) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return value.st_mode & 0o7777
    }
}
