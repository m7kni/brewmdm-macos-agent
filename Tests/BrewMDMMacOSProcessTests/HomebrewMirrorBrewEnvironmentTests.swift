#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

/// The brew.env files Homebrew loads after the agent's environment (7.0.17
/// bin/brew export_homebrew_env_file): under a mirror boundary a HOMEBREW_
/// line in one of them replaces the boundary, so the agent refuses first.
@Suite("Homebrew mirror boundary and brew.env")
struct HomebrewMirrorBrewEnvironmentTests {
    /// What the package runs set: the protected baseline, a managed setting and
    /// the boundary overlay are all names a brew.env line must not repeat.
    private static let agentEnvironment: [String: String] = [
        "HOME": "/nonexistent-home",
        "XDG_CONFIG_HOME": "/nonexistent-xdg",
        "HOMEBREW_NO_ANALYTICS": "1",
        "HOMEBREW_NO_AUTO_UPDATE": "1",
        "HOMEBREW_CACHE": "/cache",
    ]
    private static let names = HomebrewMirrorBrewEnvironment.agentNames(childEnvironment: agentEnvironment)

    private func refusal(_ text: String) -> HomebrewMirrorBrewEnvironment.Refusal? {
        HomebrewMirrorBrewEnvironment.refusal(contents: Data(text.utf8), agentNames: Self.names)
    }

    @Test("a brew.env that sets HOMEBREW_CURLRC is refused")
    func curlrcLineIsRefused() {
        #expect(refusal("HOMEBREW_CURLRC=/tmp/open.curlrc\n") == .unpermittedLine)
        #expect(refusal("# note\nHOMEBREW_CURLRC=\n") == .unpermittedLine)
    }

    @Test("a line naming a variable the agent sets is refused, an empty value included")
    func agentSetNamesAreRefused() {
        // Empty HOMEBREW_NO_AUTO_UPDATE re-enables Git auto-update.
        #expect(refusal("HOMEBREW_NO_AUTO_UPDATE=\n") == .unpermittedLine)
        #expect(refusal("HOMEBREW_NO_ANALYTICS=0\n") == .unpermittedLine)
        for name in ["HOMEBREW_API_DOMAIN", "HOMEBREW_ARTIFACT_DOMAIN", "HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK",
                     "HOMEBREW_CACHE", "HOMEBREW_CURLRC"] {
            #expect(refusal(name + "=x\n") == .unpermittedLine)
        }
    }

    @Test("a name outside the permitted settings is refused")
    func unpermittedNamesAreRefused() {
        for name in ["HOMEBREW_NO_INSTALL_FROM_API", "HOMEBREW_CORE_GIT_REMOTE", "HOMEBREW_VERIFY_ATTESTATIONS",
                     "HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY", "HOMEBREW_DOCKER_REGISTRY_TOKEN", "HOMEBREW_XDG_CONFIG_HOME",
                     "HOMEBREW_BREW_GIT_REMOTE", "HOMEBREW_"] {
            #expect(refusal(name + "=1\n") == .unpermittedLine, "\(name)")
        }
    }

    @Test("every HOMEBREW_ line must be exactly NAME=value")
    func malformedLinesAreRefused() {
        #expect(refusal("HOMEBREW_BAT\n") == .unpermittedLine)
        #expect(refusal("HOMEBREW_BAT =1\n") == .unpermittedLine)
        #expect(refusal("homebrew_curlrc=/x\n") == .unpermittedLine)
        #expect(refusal("Homebrew_Bat=1\n") == .unpermittedLine)
        #expect(refusal("HOMEBREW_BAT=1\nHOMEBREW_NO_INSTALL_FROM_API=1") == .unpermittedLine)
    }

    @Test("what bash read strips does not hide a line")
    func leadingBlanksAndLineEndingsDoNotHideALine() {
        #expect(refusal("  HOMEBREW_CURLRC=/x\n") == .unpermittedLine)
        #expect(refusal("\t HOMEBREW_CURLRC=/x\n") == .unpermittedLine)
        // One Character in Swift, but two lines to a shell script.
        #expect(refusal("HOMEBREW_BAT=1\r\nHOMEBREW_CURLRC=/x\r\n") == .unpermittedLine)
        #expect(refusal("HOMEBREW_BAT=1\nHOMEBREW_CURLRC=/x") == .unpermittedLine)
        #expect(HomebrewMirrorBrewEnvironment.refusal(
            contents: Data("HOMEBREW_BAT=1\nHOME".utf8) + Data([0]) + Data("BREW_CURLRC=/x\n".utf8),
            agentNames: Self.names
        ) == .unpermittedLine)
    }

    @Test("comments, blank lines, other variables and permitted settings the agent leaves alone are admitted")
    func harmlessFilesAreAdmitted() {
        #expect(refusal("") == nil)
        #expect(refusal("\n\n# HOMEBREW_CURLRC=/x\n  # HOMEBREW_NO_AUTO_UPDATE=\n") == nil)
        #expect(refusal("EDITOR=vi\nPATH=/x\n") == nil)
        #expect(refusal("HOMEBREW_AUTO_UPDATE_SECS=300\nHOMEBREW_NO_COLOR=1\r\n") == nil)
        #expect(refusal("HOMEBREW_BAT=\n") == nil)
    }

    @Test("an oversized file is refused")
    func oversizedContentsAreRefused() {
        let big = String(repeating: "# padding\n", count: HomebrewMirrorBrewEnvironment.maximumFileBytes / 5)
        #expect(refusal(big) == .oversized)
    }

    // MARK: Files

    private func withDirectory(_ body: (String) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("brewenv-" + UUID().uuidString.lowercased()).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try body(directory)
    }

    private func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    @Test("an absent file is fine, and so is a dangling link")
    func absentFilesAreAdmitted() throws {
        try withDirectory { directory in
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/none", agentNames: Self.names) == nil)
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/none/deeper", agentNames: Self.names) == nil)
            try FileManager.default.createSymbolicLink(atPath: directory + "/dangling", withDestinationPath: directory + "/gone")
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/dangling", agentNames: Self.names) == nil)
        }
    }

    @Test("a symbolic link is followed as brew follows it")
    func linksAreFollowed() throws {
        try withDirectory { directory in
            try write("HOMEBREW_CURLRC=/x\n", to: directory + "/target")
            try write("HOMEBREW_BAT=1\n", to: directory + "/fine")
            try FileManager.default.createSymbolicLink(atPath: directory + "/bad", withDestinationPath: directory + "/target")
            try FileManager.default.createSymbolicLink(atPath: directory + "/ok", withDestinationPath: directory + "/fine")
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/bad", agentNames: Self.names) == .unpermittedLine)
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/ok", agentNames: Self.names) == nil)
        }
    }

    @Test("an oversized, non-regular or unreadable file is refused without blocking")
    func unsafeFilesAreRefused() throws {
        try withDirectory { directory in
            try write(String(repeating: "# padding\n", count: HomebrewMirrorBrewEnvironment.maximumFileBytes / 5), to: directory + "/big")
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/big", agentNames: Self.names) == .oversized)
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory, agentNames: Self.names) == .unreadable)
            #expect(mkfifo(directory + "/fifo", 0o600) == 0)
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/fifo", agentNames: Self.names) == .unreadable)
            try FileManager.default.createSymbolicLink(atPath: directory + "/loop", withDestinationPath: directory + "/loop")
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/loop", agentNames: Self.names) == .unreadable)
        }
    }

    @Test("the user file follows bin/brew: XDG_CONFIG_HOME, else HOME")
    func userFileLocation() {
        let system = ["/etc/a", "/prefix/b"]
        #expect(HomebrewMirrorBrewEnvironment.filePaths(
            childEnvironment: ["XDG_CONFIG_HOME": "/exec", "HOME": "/home"], systemPaths: system
        ) == ["/etc/a", "/prefix/b", "/exec/homebrew/brew.env"])
        #expect(HomebrewMirrorBrewEnvironment.filePaths(
            childEnvironment: ["HOME": "/private/var/db/brewmdm"], systemPaths: system
        ) == ["/etc/a", "/prefix/b", "/private/var/db/brewmdm/.homebrew/brew.env"])
        #expect(HomebrewMirrorBrewEnvironment.filePaths(
            childEnvironment: ["XDG_CONFIG_HOME": "", "HOME": "/home"], systemPaths: system
        ) == ["/etc/a", "/prefix/b", "/home/.homebrew/brew.env"])
        #expect(HomebrewMirrorBrewEnvironment.filePaths(childEnvironment: [:], systemPaths: system) == nil)
        #expect(HomebrewMirrorBrewEnvironment.refusal(childEnvironment: [:], systemPaths: system) == .unreadable)
        #expect(HomebrewMirrorBrewEnvironment.systemFilePath == "/etc/homebrew/brew.env")
        #expect(HomebrewMirrorBrewEnvironment.prefixFilePath == "/opt/homebrew/etc/homebrew/brew.env")
    }

    @Test("the system, prefix and user files are each checked, and only they")
    func everyFileIsChecked() throws {
        try withDirectory { directory in
            let system = [directory + "/etc/brew.env", directory + "/prefix/brew.env"]
            let readOnlyEnvironment = ["HOME": directory + "/home", "HOMEBREW_NO_AUTO_UPDATE": "1"]
            let user = directory + "/home/.homebrew/brew.env"
            #expect(HomebrewMirrorBrewEnvironment.refusal(childEnvironment: readOnlyEnvironment, systemPaths: system) == nil)
            for (path, line) in [
                (system[0], "HOMEBREW_CURLRC=/x\n"),
                (system[1], "HOMEBREW_NO_AUTO_UPDATE=\n"),
                (user, "HOMEBREW_NO_INSTALL_FROM_API=1\n"),
            ] {
                try write(line, to: path)
                #expect(
                    HomebrewMirrorBrewEnvironment.refusal(childEnvironment: readOnlyEnvironment, systemPaths: system)
                        == .unpermittedLine,
                    "\(path)"
                )
                try FileManager.default.removeItem(atPath: path)
            }
            try write("HOMEBREW_AUTO_UPDATE_SECS=300\n", to: user)
            #expect(HomebrewMirrorBrewEnvironment.refusal(childEnvironment: readOnlyEnvironment, systemPaths: system) == nil)
            // A package run's user file is under its execution home, not HOME.
            let packageEnvironment = readOnlyEnvironment.merging(["XDG_CONFIG_HOME": directory + "/exec"]) { $1 }
            try write("HOMEBREW_CURLRC=/x\n", to: directory + "/exec/homebrew/brew.env")
            #expect(HomebrewMirrorBrewEnvironment.refusal(childEnvironment: packageEnvironment, systemPaths: system) == .unpermittedLine)
        }
    }
}
