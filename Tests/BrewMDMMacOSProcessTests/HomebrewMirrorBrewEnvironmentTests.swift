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
        "HOMEBREW_NO_ASK": "1",
        "HOMEBREW_NO_AUTO_UPDATE": "1",
        "HOMEBREW_CACHE": "/cache",
        "HOMEBREW_GITHUB_API_TOKEN": "__BREWMDM_SYNTHETIC_TOKEN__",
    ]
    private static let agent = HomebrewMirrorBrewEnvironment.AgentEnvironment(
        childEnvironment: agentEnvironment,
        protectedNames: ["HOME", "XDG_CONFIG_HOME", "HOMEBREW_NO_ANALYTICS", "HOMEBREW_NO_ASK", "HOMEBREW_CACHE"]
    )

    private func refusal(_ text: String) -> HomebrewMirrorBrewEnvironment.Reason? {
        HomebrewMirrorBrewEnvironment.refusal(contents: Data(text.utf8), agent: Self.agent)
    }

    @Test("a brew.env that sets HOMEBREW_CURLRC is refused")
    func curlrcLineIsRefused() {
        #expect(refusal("HOMEBREW_CURLRC=/tmp/open.curlrc\n") == .unpermittedLine)
        #expect(refusal("# note\nHOMEBREW_CURLRC=\n") == .unpermittedLine)
    }

    @Test("a line giving a variable the agent sets another value is refused, an empty value included")
    func agentSetNamesAreRefused() {
        // Empty HOMEBREW_NO_AUTO_UPDATE re-enables Git auto-update.
        #expect(refusal("HOMEBREW_NO_AUTO_UPDATE=\n") == .unpermittedLine)
        #expect(refusal("HOMEBREW_NO_ANALYTICS=0\n") == .unpermittedLine)
        for name in ["HOMEBREW_API_DOMAIN", "HOMEBREW_ARTIFACT_DOMAIN", "HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK",
                     "HOMEBREW_CACHE", "HOMEBREW_CURLRC"] {
            #expect(refusal(name + "=x\n") == .unpermittedLine)
        }
    }

    @Test("a line that repeats the agent's own value changes nothing and is admitted")
    func repeatedAgentValuesAreAdmitted() {
        // A managed setting, and a baseline name that is not one.
        #expect(refusal("HOMEBREW_NO_ANALYTICS=1\nHOMEBREW_NO_AUTO_UPDATE=1\n") == nil)
        #expect(refusal("HOMEBREW_NO_ASK=1\n") == nil)
        // bash strips the blanks, so brew exports exactly the agent's value.
        #expect(refusal("  HOMEBREW_NO_ANALYTICS=1 \t\n") == nil)
        for line in ["HOMEBREW_NO_ANALYTICS=", "HOMEBREW_NO_ANALYTICS=  ", "HOMEBREW_NO_ANALYTICS=11",
                     "HOMEBREW_NO_ANALYTICS= 1", "HOMEBREW_NO_ANALYTICS=1\r", "HOMEBREW_NO_ANALYTICS=\"1\"",
                     "HOMEBREW_NO_ANALYTICS+=1", "HOMEBREW_NO_ASK=0"] {
            #expect(refusal(line + "\n") == .unpermittedLine, "\(line)")
        }
        // One equal line does not excuse a later one that is not.
        #expect(refusal("HOMEBREW_NO_ANALYTICS=1\nHOMEBREW_NO_ANALYTICS=\n") == .unpermittedLine)
    }

    @Test("a boundary name or a credential is refused even when it repeats the agent's value")
    func repeatedBoundaryValuesAreRefused() {
        #expect(refusal("HOMEBREW_CACHE=/cache\n") == .unpermittedLine)
        #expect(refusal("HOMEBREW_GITHUB_API_TOKEN=__BREWMDM_SYNTHETIC_TOKEN__\n") == .unpermittedLine)
        let boundary = HomebrewMirrorBrewEnvironment.AgentEnvironment(
            childEnvironment: ["HOMEBREW_CURLRC": "/x", "HOMEBREW_API_DOMAIN": "https://mirror.internal.example"],
            protectedNames: ["HOMEBREW_CURLRC", "HOMEBREW_API_DOMAIN"]
        )
        for line in ["HOMEBREW_CURLRC=/x\n", "HOMEBREW_API_DOMAIN=https://mirror.internal.example\n"] {
            #expect(HomebrewMirrorBrewEnvironment.refusal(contents: Data(line.utf8), agent: boundary) == .unpermittedLine)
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

    @Test("a HOMEBREW_ name that is not valid UTF-8 is refused, never skipped")
    func invalidUTF8NameIsRefused() {
        let invalid = Data("HOMEBREW_".utf8) + Data([0xFF, 0xFE]) + Data("=1\n".utf8)
        #expect(HomebrewMirrorBrewEnvironment.refusal(contents: invalid, agent: Self.agent) == .unpermittedLine)
        let afterValid = Data("# ok\nHOMEBREW_NO_ANALYTICS=1\n".utf8) + invalid
        #expect(HomebrewMirrorBrewEnvironment.refusal(contents: afterValid, agent: Self.agent) == .unpermittedLine)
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
            agent: Self.agent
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
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/none", agent: Self.agent) == nil)
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/none/deeper", agent: Self.agent) == nil)
            try FileManager.default.createSymbolicLink(atPath: directory + "/dangling", withDestinationPath: directory + "/gone")
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/dangling", agent: Self.agent) == nil)
        }
    }

    @Test("a symbolic link is followed as brew follows it")
    func linksAreFollowed() throws {
        try withDirectory { directory in
            try write("HOMEBREW_CURLRC=/x\n", to: directory + "/target")
            try write("HOMEBREW_BAT=1\n", to: directory + "/fine")
            try FileManager.default.createSymbolicLink(atPath: directory + "/bad", withDestinationPath: directory + "/target")
            try FileManager.default.createSymbolicLink(atPath: directory + "/ok", withDestinationPath: directory + "/fine")
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/bad", agent: Self.agent) == .unpermittedLine)
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/ok", agent: Self.agent) == nil)
        }
    }

    @Test("an oversized, non-regular or unreadable file is refused without blocking")
    func unsafeFilesAreRefused() throws {
        try withDirectory { directory in
            try write(String(repeating: "# padding\n", count: HomebrewMirrorBrewEnvironment.maximumFileBytes / 5), to: directory + "/big")
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/big", agent: Self.agent) == .oversized)
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory, agent: Self.agent) == .unreadable)
            #expect(mkfifo(directory + "/fifo", 0o600) == 0)
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/fifo", agent: Self.agent) == .unreadable)
            try FileManager.default.createSymbolicLink(atPath: directory + "/loop", withDestinationPath: directory + "/loop")
            #expect(HomebrewMirrorBrewEnvironment.refusal(filePath: directory + "/loop", agent: Self.agent) == .unreadable)
        }
    }

    private func synthetic(_ directory: String) -> HomebrewMirrorBrewEnvironment.Locations {
        .init(
            systemFile: directory + "/etc/brew.env", prefix: directory + "/prefix",
            usrLocalBrew: directory + "/usr-local/bin/brew"
        )
    }

    private func link(_ path: String, to target: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
    }

    @Test("the user file follows bin/brew: XDG_CONFIG_HOME, else HOME")
    func userFileLocation() {
        let locations = HomebrewMirrorBrewEnvironment.Locations(
            systemFile: "/etc/a", prefix: "/prefix", usrLocalBrew: "/usr-local/bin/brew"
        )
        func paths(_ environment: [String: String]) -> [String]? {
            HomebrewMirrorBrewEnvironment.files(childEnvironment: environment, locations: locations)?
                .map { $0.file.rawValue + " " + $0.path }
        }
        let system = ["system /etc/a", "prefix /prefix/etc/homebrew/brew.env"]
        #expect(paths(["XDG_CONFIG_HOME": "/exec", "HOME": "/home"]) == system + ["userXDG /exec/homebrew/brew.env"])
        #expect(paths(["HOME": "/private/var/db/brewmdm"])
            == system + ["userHome /private/var/db/brewmdm/.homebrew/brew.env"])
        #expect(paths(["XDG_CONFIG_HOME": "", "HOME": "/home"]) == system + ["userHome /home/.homebrew/brew.env"])
        #expect(paths([:]) == nil)
        #expect(HomebrewMirrorBrewEnvironment.refusal(childEnvironment: [:], protectedNames: [], locations: locations)
            == .init(file: .userHome, reason: .unreadable))
        #expect(HomebrewMirrorBrewEnvironment.systemFilePath == "/etc/homebrew/brew.env")
        #expect(HomebrewMirrorBrewEnvironment.prefixFilePath == "/opt/homebrew/etc/homebrew/brew.env")
        #expect(HomebrewMirrorBrewEnvironment.Locations.homebrew.usrLocalBrew == "/usr/local/bin/brew")
    }

    @Test("the system, prefix and user files are each checked, only they, and each refusal is reported by file and reason")
    func everyFileIsChecked() throws {
        try withDirectory { directory in
            let locations = synthetic(directory)
            let reporter = RecordingBrewEnvironmentRefusals()
            let check = HomebrewMirrorBrewEnvironmentCheck(locations: locations, reporter: reporter)
            let readOnlyEnvironment = ["HOME": directory + "/home", "HOMEBREW_NO_AUTO_UPDATE": "1"]
            let protected: Set<String> = ["HOME", "HOMEBREW_NO_AUTO_UPDATE"]
            let user = directory + "/home/.homebrew/brew.env"
            #expect(check.refusal(childEnvironment: readOnlyEnvironment, protectedNames: protected) == nil)
            #expect(reporter.refusals.isEmpty)
            for (path, line, file) in [
                (locations.systemFile, "HOMEBREW_CURLRC=/x\n", HomebrewMirrorBrewEnvironment.File.system),
                (locations.prefixFile, "HOMEBREW_NO_AUTO_UPDATE=\n", .prefix),
                (user, "HOMEBREW_NO_INSTALL_FROM_API=1\n", .userHome),
            ] {
                try write(line, to: path)
                let refused = check.refusal(childEnvironment: readOnlyEnvironment, protectedNames: protected)
                #expect(refused == .init(file: file, reason: .unpermittedLine), "\(path)")
                #expect(reporter.refusals.last == refused)
                try FileManager.default.removeItem(atPath: path)
            }
            #expect(reporter.refusals.count == 3)
            try write("HOMEBREW_AUTO_UPDATE_SECS=300\nHOMEBREW_NO_AUTO_UPDATE=1\n", to: user)
            #expect(check.refusal(childEnvironment: readOnlyEnvironment, protectedNames: protected) == nil)
            // A package run's user file is under its execution home, not HOME.
            let packageEnvironment = readOnlyEnvironment.merging(["XDG_CONFIG_HOME": directory + "/exec"]) { $1 }
            try write("HOMEBREW_CURLRC=/x\n", to: directory + "/exec/homebrew/brew.env")
            #expect(check.refusal(childEnvironment: packageEnvironment, protectedNames: protected)
                == .init(file: .userXDG, reason: .unpermittedLine))
        }
    }

    // MARK: The prefix bin/brew switches to

    /// A synthetic Homebrew: a regular bin/brew under the prefix, and a
    /// /usr/local with its own Intel Homebrew repository.
    private func homebrewTree(_ directory: String) throws -> HomebrewMirrorBrewEnvironment.Locations {
        let locations = synthetic(directory)
        try write("#!/bin/bash\n", to: directory + "/prefix/bin/brew")
        try write("#!/bin/bash\n", to: directory + "/usr-local/Homebrew/bin/brew")
        try FileManager.default.createDirectory(atPath: directory + "/usr-local/bin", withIntermediateDirectories: true)
        return locations
    }

    @Test("a /usr/local/bin/brew link into the agent's repository is refused, however it is written")
    func usrLocalLinkIntoTheRepositoryIsRefused() throws {
        try withDirectory { directory in
            let locations = try homebrewTree(directory)
            let environment = ["HOME": directory + "/home"]
            // The file bin/brew would load after the switch.
            try write("HOMEBREW_CURLRC=/x\n", to: directory + "/usr-local/etc/homebrew/brew.env")
            #expect(HomebrewMirrorBrewEnvironment.refusal(
                childEnvironment: environment, protectedNames: ["HOME"], locations: locations
            ) == nil)
            try FileManager.default.createSymbolicLink(
                atPath: directory + "/alias", withDestinationPath: directory + "/prefix"
            )
            try FileManager.default.createSymbolicLink(
                atPath: directory + "/hop", withDestinationPath: directory + "/prefix/bin/brew"
            )
            for target in [
                directory + "/prefix/bin/brew",
                "../../prefix/bin/brew",
                directory + "/prefix/./bin//brew",
                directory + "/alias/bin/brew",
                directory + "/usr-local/../prefix/bin/brew",
                // bin/brew compares the target's directory, not the target.
                directory + "/prefix/bin/absent",
                // A chain of links that ends at the agent's brew.
                directory + "/hop",
            ] {
                try link(locations.usrLocalBrew, to: target)
                #expect(
                    HomebrewMirrorBrewEnvironment.refusal(
                        childEnvironment: environment, protectedNames: ["HOME"], locations: locations
                    ) == .init(file: .usrLocalBrew, reason: .prefixSwitch),
                    "\(target)"
                )
            }
        }
    }

    @Test("a /usr/local/bin/brew that leads to another Homebrew is admitted, one that leads nowhere is not")
    func usrLocalLinkElsewhere() throws {
        try withDirectory { directory in
            let locations = try homebrewTree(directory)
            #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == nil)
            // An Intel Homebrew beside this one.
            for target in ["../Homebrew/bin/brew", directory + "/usr-local/Homebrew/bin/brew"] {
                try link(locations.usrLocalBrew, to: target)
                #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == nil, "\(target)")
            }
            for target in ["../absent/bin/brew", "-/brew", locations.usrLocalBrew, directory + "/usr-local/bin/gone"] {
                try link(locations.usrLocalBrew, to: target)
                #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == .usrLocalBrew, "\(target)")
            }
            // A copy is not a link: bin/brew does not switch.
            try FileManager.default.removeItem(atPath: locations.usrLocalBrew)
            try write("#!/bin/bash\n", to: locations.usrLocalBrew)
            #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == nil)
        }
    }

    @Test("logical resolution removes just the last component before dot-dot")
    func markedLogicalDirectory() {
        let path = HomebrewMirrorBrewEnvironment.textuallyResolved("/prefix/\u{301}dir/../bin")
        #expect(path == "/prefix/bin")
    }

    @Test("a bash-textual dot-dot and the kernel's are both checked")
    func dotDotThroughALinkIsRefused() throws {
        try withDirectory { directory in
            let locations = try homebrewTree(directory)
            // /usr-local/bin -> elsewhere/bin: `cd ../../prefix/bin` is the
            // agent's repository by text, and another directory to the kernel.
            try FileManager.default.removeItem(atPath: directory + "/usr-local/bin")
            try write("#!/bin/bash\n", to: directory + "/other/deep/elsewhere/bin/real")
            try write("#!/bin/bash\n", to: directory + "/other/deep/prefix/bin/brew")
            try FileManager.default.createSymbolicLink(
                atPath: directory + "/usr-local/bin", withDestinationPath: directory + "/other/deep/elsewhere/bin"
            )
            try link(locations.usrLocalBrew, to: "../../prefix/bin/brew")
            #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == .usrLocalBrew)
        }
    }

    @Test("a linked bin/brew makes its own repository the one that must not be shared")
    func linkedBrewRepository() throws {
        try withDirectory { directory in
            let locations = try homebrewTree(directory)
            try write("#!/bin/bash\n", to: directory + "/prefix/Homebrew/bin/brew")
            try link(locations.prefixBrew, to: "../Homebrew/bin/brew")
            #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == nil)
            // Any name in that repository's bin, not only its brew.
            try write("#!/bin/bash\n", to: directory + "/prefix/Homebrew/bin/other")
            for name in ["brew", "other"] {
                try link(locations.usrLocalBrew, to: directory + "/prefix/Homebrew/bin/" + name)
                #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == .usrLocalBrew, "\(name)")
            }
            try link(locations.usrLocalBrew, to: "../Homebrew/bin/brew")
            #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == nil)
        }
    }

    @Test("a bin directory that is a link elsewhere is refused, a moved prefix is not")
    func linkedBinDirectory() throws {
        try withDirectory { directory in
            // A prefix moved as a whole still loads the file that is checked.
            let locations = synthetic(directory)
            try write("#!/bin/bash\n", to: directory + "/volume/homebrew/bin/brew")
            try FileManager.default.createSymbolicLink(
                atPath: locations.prefix, withDestinationPath: directory + "/volume/homebrew"
            )
            #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == nil)
        }
        try withDirectory { directory in
            let locations = synthetic(directory)
            try write("#!/bin/bash\n", to: directory + "/elsewhere/bin/brew")
            try link(locations.prefixBinDirectory, to: directory + "/elsewhere/bin")
            #expect(HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == .prefixBin)
        }
    }
}

final class RecordingBrewEnvironmentRefusals: HomebrewBrewEnvironmentRefusalReporting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [HomebrewMirrorBrewEnvironment.Refusal] = []

    var refusals: [HomebrewMirrorBrewEnvironment.Refusal] { lock.withLock { recorded } }

    func report(_ refusal: HomebrewMirrorBrewEnvironment.Refusal) {
        lock.withLock { recorded.append(refusal) }
    }
}
