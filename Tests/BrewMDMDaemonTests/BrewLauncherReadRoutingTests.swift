import Foundation
import Testing

/// macos-agent #440 AC4: on a managed prefix the signed-in user cannot take
/// Homebrew's locks. The native fixture behaves as Homebrew does there:
/// "outdated" updates Homebrew first, "doctor" and the installing commands
/// check the prefix, and commands that load package data refresh it.
@Suite("managed brew launcher read routing")
struct BrewLauncherReadRoutingTests {
    @Test("no brew command that needs a prefix lock reaches native Homebrew or prints ownership advice", arguments: [
        ["outdated"], ["outdated", "--json=v2"], ["--verbose", "outdated"], ["info", "fixture-tool"], ["abv"],
        ["search", "fixture"], ["-S", "fixture"], ["desc", "fixture-tool"], ["deps", "fixture-tool"],
        ["uses", "fixture-tool"], ["leaves"], ["options", "fixture-tool"], ["missing"], ["tap-info"],
        ["vulns"], ["doctor"], ["dr"], ["home", "fixture-tool"], ["cat", "fixture-tool"], ["livecheck"],
        ["list", "--installed-on-request"], ["ls", "--full-name"], ["bundle"], ["exec", "fixture-tool"],
        ["update-if-needed"],
    ])
    func lockingReadsUseTheManagedCommand(_ arguments: [String]) throws {
        let fixture = try LauncherFixture()
        defer { fixture.remove() }
        let output = try fixture.brew(arguments)
        #expect(!output.contains("chown"))
        #expect(!output.contains("Permission denied"))
        #expect(output == (["brew"] + arguments).map { "<\($0)>" }.joined() + "\n")
    }

    @Test("commands that only read local state stay native and never refresh package data", arguments: [
        ["list"], ["ls", "--versions"], ["--verbose", "list", "outdated"], ["config"], ["--config"], ["--env"],
        ["commands"],
    ])
    func localReadsStayNative(_ arguments: [String]) throws {
        let fixture = try LauncherFixture()
        defer { fixture.remove() }
        #expect(try fixture.brew(arguments) == "native\n")
    }
}

/// The packaged launcher with its three absolute executables relocated.
private struct LauncherFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("brewmdm-launcher-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let template = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/BrewCommandPathShim/brew-command-launcher")
        var launcher = try String(contentsOf: template, encoding: .utf8)
        for (path, name) in [
            ("/Library/Application Support/BrewMDM/brewmdm-command-observer", "observer"),
            ("/usr/local/bin/brewmdm", "cli"), ("/opt/homebrew/bin/brew", "native"),
        ] {
            try #require(launcher.contains(path))
            launcher = launcher.replacingOccurrences(of: path, with: root.path + "/" + name)
        }
        try install("brew", launcher)
        try install("observer", "#!/bin/sh\nexit 0\n")
        try install("cli", "#!/bin/sh\nprintf '<%s>' \"$@\"\necho\n")
        try install("native", """
            #!/bin/sh
            if [ -z "$HOMEBREW_NO_AUTO_UPDATE" ]; then
                echo 'Fix permissions by running: sudo chown -R user /opt/homebrew/var/homebrew'
                exit 1
            fi
            if [ -z "$HOMEBREW_NO_INSTALL_FROM_API" ]; then
                echo 'Error: Permission denied @ rb_sysopen - /opt/homebrew/var/homebrew/locks/packages.download.lock'
                exit 1
            fi
            echo native

            """)
    }

    func brew(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = root.appendingPathComponent("brew")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return String(bytes: output, encoding: .utf8) ?? ""
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    private func install(_ name: String, _ body: String) throws {
        let url = root.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
