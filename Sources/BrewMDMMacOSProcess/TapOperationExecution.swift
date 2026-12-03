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
        // `brew tap` receives two fixed, independently constructed argv
        // elements.  There is no shell and no caller command string.
        try await launcher.launch(
            arguments: ["tap", name, remote],
            environment: Self.publicGitEnvironment
        )
    }

    package static let publicGitEnvironment: [String: String] = [
        // Prevent Git from consulting the user's global or system config,
        // including credential helpers and custom trust configuration.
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

    // A documented Homebrew Ruby external command runs after bin/brew's env -i.
    // HOMEBREW_GIT_PATH cannot carry this policy: current Homebrew only uses
    // that suggestion if neither its brewed nor its system Git is suitable.
    static func gitCommandSource() throws -> String {
        let policyData = try JSONEncoder().encode(publicGitEnvironment)
        guard let policy = String(validating: policyData, as: UTF8.self) else {
            throw TapOperationExecutionError.launchFailed
        }
        return """
        begin
          require "json"
          ENV.update(JSON.parse(<<~'GIT_POLICY'))
          \(policy)
          GIT_POLICY
          name, admitted = ARGV
          abort "Invalid tap arguments" unless ARGV.size == 2
          home = ENV.fetch("HOME")
          Dir.chdir(home)
          ENV["GIT_CEILING_DIRECTORIES"] = File.dirname(home)

          require "tap"
          tap = Tap.fetch(name)
          # Do not enter Homebrew's existing-tap fetch or official-tap worktree
          # paths, which can read a repository's own remote and Git settings.
          abort "Tap is not a new third-party tap" if tap.path.exist? || tap.path.symlink? ||
            tap.core_tap? || tap.core_cask_tap?

          # --get-url applies Git's URL resolution but never makes a request.
          # Compare the whole URL, without reporting the rejected value.
          effective = IO.popen(["git", "ls-remote", "--get-url", "--", admitted], &:read)
          abort "Tap origin differs from admission" unless $?.success? && effective == admitted + "\\n"
          tap.install(clone_target: admitted, verify: true)
        rescue LoadError
          # Homebrew's external-command loader can swallow a LoadError.
          abort "Homebrew tap support unavailable"
        end
        """
    }

    package static func isCanonicalPublicRemote(_ value: String) -> Bool {
        guard value.hasPrefix("https://"),
              let slash = value.dropFirst(8).firstIndex(of: "/")
        else { return false }
        let authority = value[value.index(value.startIndex, offsetBy: 8)..<slash]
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
              components.string == value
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
        guard path.hasPrefix("/"),
              path != "/",
              !path.hasSuffix("/"),
              !path.contains("\\"),
              !path.contains("%")
        else { return false }
        return path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
