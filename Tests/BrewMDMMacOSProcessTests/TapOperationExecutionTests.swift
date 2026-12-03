import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("public tap execution")
struct TapOperationExecutionTests {
    @Test("an authentication-requiring public remote fails closed without a credential lookup")
    func authenticationRequiredFailsClosed() async throws {
        let launcher = RecordingTapLauncher(result: .authenticationRequired)
        let executor = TapOperationExecutor(launcher: launcher)

        await #expect(throws: TapOperationExecutionError.authenticationRequired) {
            try await executor.execute(name: "acme/tools", remote: "https://github.com/acme/homebrew-tools")
        }

        #expect(await launcher.invocations == [["tap", "acme/tools", "https://github.com/acme/homebrew-tools"]])
        #expect(await launcher.credentialLookupCount == 0)
    }

    @Test(arguments: [
        "https://user@github.com/acme/homebrew-tools",
        "https://github.com:443/acme/homebrew-tools",
        "https://github.com/acme/homebrew-tools?token=x",
        "https://github.com/acme/homebrew-tools#fragment",
        "https://127.0.0.1/acme/homebrew-tools",
        "https://localhost/acme/homebrew-tools",
        "https://host.local/acme/homebrew-tools",
        "https://intranet/acme/homebrew-tools",
        "https://github.com./acme/homebrew-tools",
        "https://a..b/acme/homebrew-tools",
        "https://-github.com/acme/homebrew-tools",
        "https://github.com/acme//homebrew-tools",
        "https://github.com/acme/%2e/homebrew-tools",
        "https://github.com/acme/homebrew-tools/",
    ])
    func noncanonicalOrNonpublicRemoteIsRefusedBeforeLaunch(_ remote: String) async throws {
        let launcher = RecordingTapLauncher(result: .succeeded)
        let executor = TapOperationExecutor(launcher: launcher)

        await #expect(throws: TapOperationExecutionError.invalidRemote) {
            try await executor.execute(name: "acme/tools", remote: remote)
        }
        #expect(await launcher.invocations.isEmpty)
    }

    @Test("a canonical public remote constructs fixed distinct executable arguments")
    func publicTapUsesFixedArguments() throws {
        let specification = try HomebrewProcessSpecification(
            tapName: "acme/tools", remote: "https://github.com/acme/homebrew-tools"
        )
        #expect(specification.arguments == [
            "tap", "acme/tools", "https://github.com/acme/homebrew-tools",
        ])
    }

    @Test("Git ignores a system URL rewrite but refuses an effective origin mismatch", arguments: [false, true])
    func tapGitPolicySurvivesEnvironmentReset(forceEffectiveRewrite: Bool) async throws {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = root.appending(path: "homes")
        try FileManager.default.createDirectory(
            at: homes, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let systemConfig = root.appending(path: "gitconfig")
        try "[url \"https://other.example.invalid/\"]\n\tinsteadOf = https://tap.example.invalid/\n"
            .write(to: systemConfig, atomically: true, encoding: .utf8)
        // Substitute only the tap install, not Git. The synthetic system file
        // is installed after the reset so the test never writes /etc/gitconfig.
        try #"""
        class Tap
          def self.fetch(_name); new; end
          def path; require 'pathname'; Pathname.new(ENV.fetch('HOME')).join('absent-tap'); end
          def core_tap?; false; end
          def core_cask_tap?; false; end
          def install(clone_target:, verify:)
            abort unless verify && ENV['GIT_TERMINAL_PROMPT'] == '0' &&
              ENV['GIT_ASKPASS'] == '/usr/bin/false' && ENV['SSH_AUTH_SOCK'].nil? &&
              ENV['HOMEBREW_GITHUB_API_TOKEN'].nil?
            puts IO.popen(['git', 'ls-remote', '--get-url', '--', clone_target], &:read)
          end
        end
        """#.write(to: root.appending(path: "tap.rb"), atomically: true, encoding: .utf8)

        if forceEffectiveRewrite {
            // Model Git still resolving another origin, independently of the
            // system configuration. Git itself applies this command-line rule.
            let git = root.appending(path: "git")
            try #"""
            #!/bin/sh
            exec /usr/bin/git -c 'url.https://other.example.invalid/.insteadOf=https://tap.example.invalid/' "$@"

            """#.write(to: git, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
        }
        let process = ResettingTapProcessExecutor(fixturePath: root.path)
        let runner = MacOSHomebrewProcessRunner(
            executor: process,
            tapRepositoryConfiguration: TapRepositoryConfiguration(tapsRoot: root.path),
            makeTapExecutionHome: { try TapExecutionHome(parentPath: homes.path) },
            brewEnvironment: HomebrewMirrorBrewEnvironmentCheck(
                locations: .init(systemFile: root.appending(path: "brew.env").path,
                                 prefix: root.path, usrLocalBrew: root.appending(path: "other-brew").path),
                reporter: DarwinHomebrewBrewEnvironmentRefusalReporter()
            )
        )
        let remote = "https://tap.example.invalid/acme/homebrew-tools"
        if forceEffectiveRewrite {
            await #expect(throws: MacOSHomebrewProcessError.exitedNonZero) {
                _ = try await runner.runTap(name: "acme/tools", remote: remote,
                                            gitEnvironment: TapOperationExecutor.publicGitEnvironment)
            }
        } else {
            let output = try await runner.runTap(name: "acme/tools", remote: remote,
                                                 gitEnvironment: TapOperationExecutor.publicGitEnvironment)
            let outputText = try #require(String(validating: output, as: UTF8.self))
            #expect(outputText == remote + "\n")

            try "https_proxy=https://other.example.invalid\n"
                .write(to: root.appending(path: "brew.env"), atomically: true, encoding: .utf8)
            await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
                _ = try await runner.runTap(name: "acme/tools", remote: remote,
                                            gitEnvironment: TapOperationExecutor.publicGitEnvironment)
            }
        }
    }

    @Test("a pre-existing tap repository config is refused before the tap process launches")
    func repositoryLocalGitConfigIsRefusedBeforeLaunch() async throws {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
        let repository = root.appending(path: "acme/homebrew-tools/.git")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = root.appending(path: "homes")
        try FileManager.default.createDirectory(
            at: homes, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try "[http]\n\textraHeader = Authorization: Basic should-not-reach-git\n\tproxy = http://127.0.0.1:8080\n"
            .write(to: repository.appending(path: "config"), atomically: true, encoding: .utf8)

        let process = RecordingTapProcessExecutor()
        let runner = MacOSHomebrewProcessRunner(
            executor: process,
            tapRepositoryConfiguration: TapRepositoryConfiguration(tapsRoot: root.path),
            makeTapExecutionHome: { try TapExecutionHome(parentPath: homes.path) }
        )
        let executor = TapOperationExecutor(launcher: MacOSTapOperationLauncher(runner: runner))

        await #expect(throws: TapOperationExecutionError.launchFailed) {
            try await executor.execute(name: "acme/tools", remote: "https://github.com/acme/homebrew-tools")
        }
        #expect(await process.arguments.isEmpty)
    }

    @Test("repository-local Git metadata is refused before a tap can launch")
    func repositoryLocalGitMetadataIsRefused() throws {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
        let metadata = root.appending(path: "acme/homebrew-tools/.git")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configuration = TapRepositoryConfiguration(tapsRoot: root.path)
        #expect(throws: MacOSHomebrewProcessError.launchFailed) {
            try configuration.validate(tapName: "acme/tools")
        }
    }

    @Test("the frozen K2 public-remote corpus retains its digest and endpoint verdicts")
    func frozenPublicRemoteCorpusMatchesEndpointValidator() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/tap-public-remotes.v1.json")
        let bytes = try Data(contentsOf: url)
        #expect(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            == "787ca3547e829c54ee3e121e8b1f8c97958be42cf145f876ed03ba66463302be")

        for vector in try JSONDecoder().decode([PublicRemoteVector].self, from: bytes) {
            #expect(TapOperationExecutor.isCanonicalPublicRemote(vector.remote)
                == (vector.expected == "accept"), "unexpected endpoint verdict for \(vector.remote)")
        }
    }
}

private struct ResettingTapProcessExecutor: HomebrewProcessExecuting {
    let fixturePath: String

    func execute(specification: HomebrewProcessSpecification, environment: [String: String]) async throws -> Data {
        let shell = #"""
        fixture=$1; shift
        # Keep only this test's subset of bin/brew's allowlist. GIT_* is absent.
        # Seed the alternate system file in the child as if it were /etc/gitconfig.
        if [ "$1" = tap ]; then
          git_home=${HOME:?}
          exec /usr/bin/env -i HOME="$git_home" PATH=/usr/bin:/bin GIT_CONFIG_SYSTEM="$fixture/gitconfig" \
            /usr/bin/git ls-remote --get-url -- "$3"
        fi
        command_file="${HOMEBREW_PATH%%:*}/brew-$1.rb"
        [ -x "$command_file" ] || exit 1
        exec /usr/bin/env -i HOME="${HOME:?}" PATH="$fixture:/usr/bin:/bin" HOMEBREW_PATH="${HOMEBREW_PATH:?}" \
          GIT_CONFIG_SYSTEM="$fixture/gitconfig" /usr/bin/ruby -I "$fixture" \
          "$command_file" "$2" "$3"
        """#
        return try await POSIXHomebrewProcessExecutor(
            spawner: FixedHomebrewProcessSpawner(executablePath: "/bin/sh")
        ).execute(
            specification: HomebrewProcessSpecification(testArguments:
                ["-c", shell, "brew-reset-fixture", fixturePath] + specification.arguments),
            environment: environment
        )
    }
}

private struct PublicRemoteVector: Decodable {
    let remote: String
    let expected: String
}

private actor RecordingTapLauncher: TapOperationLaunching {
    enum Result: Sendable { case succeeded, authenticationRequired }
    private let result: Result
    private(set) var invocations: [[String]] = []
    private(set) var credentialLookupCount = 0

    init(result: Result) { self.result = result }

    func launch(arguments: [String], environment: [String: String]) async throws {
        invocations.append(arguments)
        #expect(environment["GIT_TERMINAL_PROMPT"] == "0")
        #expect(environment["GIT_ALLOW_PROTOCOL"] == "https")
        #expect(environment["GIT_CONFIG_GLOBAL"] == "/dev/null")
        #expect(environment["GIT_CONFIG_NOSYSTEM"] == "1")
        if result == .authenticationRequired { throw TapOperationExecutionError.authenticationRequired }
    }
}

private actor RecordingTapProcessExecutor: HomebrewProcessExecuting {
    private(set) var arguments: [[String]] = []

    func execute(
        specification: HomebrewProcessSpecification,
        environment _: [String: String]
    ) async throws -> Data {
        arguments.append(specification.arguments)
        return Data()
    }
}
