import BrewMDMProtocol
import Foundation

// Public tap execution has a deliberately separate authority seam.  Package
// mutation accepts package references; a tap is an HTTPS remote and must never
// be smuggled through the package-admission vocabulary.
package enum TapOperationExecutionError: Error, Equatable, Sendable {
    case invalidRemote
    case authenticationRequired
    case launchFailed
}

package protocol TapOperationLaunching: Sendable {
    func launch(arguments: [String], environment: [String: String]) async throws
}

package struct MacOSTapOperationLauncher: TapOperationLaunching, Sendable {
    private let runner: MacOSHomebrewProcessRunner

    package init() { runner = MacOSHomebrewProcessRunner() }

    init(processExecutor: any HomebrewProcessExecuting) {
        runner = MacOSHomebrewProcessRunner(executor: processExecutor)
    }

    init(runner: MacOSHomebrewProcessRunner) {
        self.runner = runner
    }

    package func launch(arguments: [String], environment: [String: String]) async throws {
        guard arguments.count == 3, arguments[0] == "tap" else {
            throw TapOperationExecutionError.launchFailed
        }
        do {
            _ = try await runner.runTap(
                name: arguments[1], remote: arguments[2], gitEnvironment: environment
            )
        } catch {
            throw TapOperationExecutionError.launchFailed
        }
    }
}

package struct TapOperationExecutor: Sendable {
    private let launcher: any TapOperationLaunching

    package init(launcher: any TapOperationLaunching) {
        self.launcher = launcher
    }

    package func execute(name: String, remote: String) async throws {
        guard Self.isCanonicalPublicRemote(remote) else {
            throw TapOperationExecutionError.invalidRemote
        }
        // The tap name and origin are operands, never part of executable code.
        try await launcher.launch(
            arguments: ["tap", name, remote],
            environment: Self.publicGitEnvironment
        )
    }

    // Re-applied inside Homebrew's Ruby; bin/brew drops these at its env reset.
    package static let publicGitEnvironment: [String: String] = [
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_ALLOW_PROTOCOL": "https",
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_ASKPASS": "/usr/bin/false",
        "SSH_ASKPASS": "/usr/bin/false",
        // A redirect is safer refused than followed without per-hop URL
        // inspection.  This still permits the direct canonical HTTPS remote.
        "GIT_CONFIG_COUNT": "2",
        "GIT_CONFIG_KEY_0": "credential.helper",
        "GIT_CONFIG_VALUE_0": "",
        "GIT_CONFIG_KEY_1": "http.followRedirects",
        "GIT_CONFIG_VALUE_1": "false",
    ]

    package static func isCanonicalPublicRemote(_ value: String) -> Bool {
        guard value.utf8.starts(with: "https://".utf8),
              let slash = value.unicodeScalars.dropFirst(8).firstIndex(of: "/")
        else { return false }
        let authority = String(value.unicodeScalars[..<slash].dropFirst(8))
        guard !authority.contains("@"),
              !authority.contains(":"),
              let components = URLComponents(string: value),
              components.scheme == "https",
              components.host != nil,
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.string?.utf8.elementsEqual(value.utf8) == true
        else { return false }
        // URLComponents normalizes an IDNA A-label to Unicode. Validate the
        // already parsed raw authority instead so canonical ASCII punycode
        // remains admissible without admitting Unicode host spellings.
        let host = String(authority)
        guard host == host.lowercased(),
              !host.hasSuffix("."),
              host != "localhost",
              !host.hasSuffix(".local"),
              host.split(separator: ".", omittingEmptySubsequences: false).count >= 2,
              host.range(of: "^[0-9]+(?:\\.[0-9]+){3}$", options: .regularExpression) == nil
        else { return false }
        for label in host.split(separator: ".", omittingEmptySubsequences: false) where String(label).range(
            of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$",
            options: .regularExpression
        ) == nil {
            return false
        }
        let path = components.percentEncodedPath
        guard path.utf8.first == 0x2F,
              path != "/",
              path.utf8.last != 0x2F,
              !path.contains("\\"),
              !path.contains("%")
        else { return false }
        return path.unicodeScalars.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

enum TapGitBoundary {
    // `brew ruby --` passes its remaining arguments to Homebrew's Ruby after
    // bin/brew's `env -i`. Run the same Tap.install as `brew tap` without ever
    // starting a second brew (which would discard Git's settings again).
    static let program = TapOperationExecutor.publicGitEnvironment.sorted { $0.key < $1.key }
        .map { "ENV['\($0.key)'] = '\($0.value)'" }.joined(separator: "\n") + "\n" + #"""
        require "tap"
        require "utils/git"

        abort "Invalid managed tap arguments" unless ARGV.length == 2
        name, admitted = ARGV
        tap = Tap.fetch(name)
        abort "Managed taps cannot reuse a repository" if tap.path.exist? || tap.path.symlink?
        abort "Managed taps cannot use a core tap" if tap.core_tap? || tap.core_cask_tap?

        # Both the offline Git lookup and Tap.install start in a clean Git
        # context. Stop repository discovery before reaching the parent home.
        home = File.realpath(ENV.fetch("HOME"))
        ENV["GIT_CEILING_DIRECTORIES"] = File.dirname(home)
        Dir.chdir(home) do
          abort "Managed taps require an installed Git" unless Utils::Git.available?
          redirects = SystemCommand.run!("git", args: ["config", "--type=bool", "--get", "http.followRedirects"]).stdout
          abort "Managed taps require redirects to be disabled" unless redirects == "false\n"

          effective = SystemCommand.run!("git", args: ["ls-remote", "--get-url", "--", admitted]).stdout
          abort "Managed tap origin did not match its admission" unless effective == admitted + "\n"

          tap.install(clone_target: admitted, verify: true)
        end
        """#

    // bin/brew reads brew.env before its reset. Refuse any setting the tap
    // launch did not choose, including a proxy or a Git tool override.
    static func validateBrewEnvironment(
        _ environment: [String: String], locations: HomebrewMirrorBrewEnvironment.Locations
    ) throws {
        guard HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == nil,
              let files = HomebrewMirrorBrewEnvironment.files(childEnvironment: environment, locations: locations)
        else { throw MacOSHomebrewProcessError.launchFailed }
        for (_, path) in files {
            let refusal = HomebrewMirrorBrewEnvironment.inspect(filePath: path) { contents in
                guard !contents.contains(0) else { return .unpermittedLine }
                for raw in contents.split(separator: 0x0A) {
                    guard let text = String(bytes: raw, encoding: .utf8) else { return .unpermittedLine }
                    let line = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                    if line.isEmpty || line.hasPrefix("#") { continue }
                    let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard pair.count == 2, pair[0].hasPrefix("HOMEBREW_NO_"),
                          let value = environment[String(pair[0])], value == pair[1]
                    else { return .unpermittedLine }
                }
                return nil
            }
            guard refusal == nil else { throw MacOSHomebrewProcessError.launchFailed }
        }
    }
}
