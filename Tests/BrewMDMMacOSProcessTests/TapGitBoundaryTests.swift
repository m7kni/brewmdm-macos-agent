import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("tap Git after the Homebrew environment reset")
struct TapGitBoundaryTests {
    @Test func ignoresSystemGitConfigurationAndKeepsRedirectsOff() async throws {
        let output = try await launchTap()
        #expect(output == "\(admittedOrigin)\n\nfalse\nabsent\n1\nfalse\nfalse\n")
    }

    @Test(arguments: ["https://other.example/team/tools", "https://taps.example/team/other"])
    func refusesDifferentEffectiveOrigin(_ origin: String) async throws {
        await #expect(throws: MacOSHomebrewProcessError.exitedNonZero) {
            _ = try await launchTap(effectiveOrigin: origin)
        }
    }

    @Test func managedSettingSurvivesResetWithoutOverridingTapPolicy() async throws {
        let root = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = root.appending(path: "tap-homes")
        try FileManager.default.createDirectory(
            at: homes, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let store = DarwinHomebrewConfigurationStore(testDirectory: root.path)
        try store.apply(BrewConfigurationProtocolV1.encode(BrewConfigurationV1(
            hashRevision: BrewConfigurationV1Constants.hashRevision,
            revision: 1,
            issuedAt: "2026-11-28T12:00:00Z",
            settings: [
                .init(name: "HOMEBREW_NO_AUTO_UPDATE", value: .bool(false)),
                .init(name: "HOMEBREW_NO_COLOR", value: .bool(true)),
            ]
        )))
        let runner = MacOSHomebrewProcessRunner(
            executor: fixtureExecutor(root),
            tapRepositoryConfiguration: TapRepositoryConfiguration(tapsRoot: root.path),
            makeTapExecutionHome: { try TapExecutionHome(parentPath: homes.path) },
            tapManagedConfiguration: store
        )
        var input = TapOperationExecutor.publicGitEnvironment
        input["HOMEBREW_FIXTURE_UNRELATED"] = "unrelated"
        input["https_proxy"] = "http://proxy.example:8080"
        let output = try await runner.runTap(name: "team/tools", remote: admittedOrigin, gitEnvironment: input)
        let expected = "\(admittedOrigin)\n\nfalse\n1\n1\nfalse\nfalse\n"
        #expect(output == Data(expected.utf8))
    }

    private let admittedOrigin = "https://taps.example/team/tools"

    private func launchTap(effectiveOrigin: String? = nil) async throws -> String {
        let root = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        var environment = HomebrewProcessEnvironment.make(
            accountName: NSUserName(), homeDirectory: home.path, temporaryDirectory: root.path
        )
        environment.merge(TapOperationExecutor.publicGitEnvironment) { _, git in git }
        environment["HOMEBREW_FIXTURE_ORIGIN"] = effectiveOrigin
        defer {
            if let effectiveOrigin {
                // A bootstrap error must not count as an origin refusal.
                let probe = try? String(contentsOf: home.appending(path: "offline-origin"), encoding: .utf8)
                #expect(probe == "\(admittedOrigin)\n\(effectiveOrigin)\n")
                #expect(!FileManager.default.fileExists(atPath: home.appending(path: "install-started").path))
            }
        }
        let output = try await fixtureExecutor(root).execute(
            specification: HomebrewProcessSpecification(tapName: "team/tools", remote: admittedOrigin),
            environment: environment
        )
        return try #require(String(bytes: output, encoding: .utf8))
    }

    private func makeFixtureRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        var ready = false
        defer { if !ready { try? FileManager.default.removeItem(at: root) } }
        let bin = root.appending(path: "bin")
        let library = root.appending(path: "Library/Homebrew")
        let utils = library.appending(path: "utils")
        for directory in [bin, utils] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        // Run the installed Homebrew launcher, not an approximation of its allowlist.
        // Replace only its second stage: no network, Homebrew state or real Git config writes.
        let launcher = bin.appending(path: "brew")
        let installedLauncher = URL(filePath: HomebrewProcessSpecification.executablePath).resolvingSymlinksInPath()
        try FileManager.default.copyItem(at: installedLauncher, to: launcher)
        try brewStage.write(to: library.appending(path: "brew.sh"), atomically: true, encoding: .utf8)
        try gitProbe.write(to: library.appending(path: "system_command.rb"), atomically: true, encoding: .utf8)
        try tapFixture.write(to: library.appending(path: "tap.rb"), atomically: true, encoding: .utf8)
        try gitAvailability.write(to: utils.appending(path: "git.rb"), atomically: true, encoding: .utf8)
        try "[brewmdm]\n  fixture = ambient\n[http]\n  followRedirects = true\n"
            .write(to: root.appending(path: "system.gitconfig"), atomically: true, encoding: .utf8)

        ready = true
        return root
    }

    private func fixtureExecutor(_ root: URL) -> POSIXHomebrewProcessExecutor {
        POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(
            executablePath: root.appending(path: "bin/brew").path
        ))
    }
}

private let brewStage = #"""
    # This must be reached through bin/brew's env reset. A setup error has a distinct exit code.
    [[ -z "${GIT_CONFIG_NOSYSTEM+x}" ]] || exit 90
    export GIT_CONFIG_SYSTEM="${HOMEBREW_PREFIX}/system.gitconfig"
    cd "$HOME" || exit 91
    case "$1" in
      tap)
        shift
        exec /usr/bin/ruby -I "${HOMEBREW_LIBRARY}/Homebrew" -rtap \
          -e 'Tap.fetch(ARGV.fetch(0)).install(clone_target: ARGV.fetch(1), verify: true)' "$@"
        ;;
      ruby)
        [[ "$2" == -- ]] || exit 92
        shift 2
        exec /usr/bin/ruby -I "${HOMEBREW_LIBRARY}/Homebrew" "$@"
        ;;
      *) exit 93 ;;
    esac
    """#

private let gitProbe = #"""
    module SystemCommand
      def self.run!(executable, args:, **)
        # Resolve an HTTPS URL locally. The fixture may then report a different effective origin.
        resolved = IO.popen(["/usr/bin/#{executable}", *args], &:read)
        abort "fixture Git probe failed" unless $?.success?
        if args.include?("--get-url") && (fixture = ENV["HOMEBREW_FIXTURE_ORIGIN"])
          File.write("offline-origin", resolved + fixture + "\n")
          resolved = fixture + "\n"
        end
        Struct.new(:stdout).new(resolved)
      end
    end
    """#

private let gitAvailability = #"""
    # Homebrew's utils/git loads SystemCommand. Keep that dependency in the fixture.
    require "system_command"

    module Utils
      module Git
        def self.available?; File.executable?("/usr/bin/git"); end
      end
    end
    """#

private let tapFixture = #"""
    require "pathname"
    class Tap
      def self.fetch(name)
        abort "wrong tap" unless name == "team/tools"
        new
      end

      def core_tap?; false; end
      def core_cask_tap?; false; end
      def path; Pathname.new("missing-tap"); end

      def install(clone_target:, verify:)
        File.write("install-started", "")
        abort "verification disabled" unless verify
        puts clone_target
        puts IO.popen(["/usr/bin/git", "config", "--get", "brewmdm.fixture"], &:read)
        puts IO.popen(["/usr/bin/git", "config", "--get", "http.followRedirects"], &:read)
        puts ENV.fetch("HOMEBREW_NO_COLOR", "absent")
        puts ENV.fetch("HOMEBREW_NO_AUTO_UPDATE", "absent")
        puts ENV.key?("HOMEBREW_FIXTURE_UNRELATED")
        puts ENV.key?("https_proxy")
      end
    end
    """#
