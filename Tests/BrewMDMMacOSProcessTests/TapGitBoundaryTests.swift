import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("tap Git after the Homebrew environment reset")
struct TapGitBoundaryTests {
    @Test func ignoresSystemGitConfigurationAndKeepsRedirectsOff() async throws {
        let output = try await launchTap()
        #expect(output == "\(admittedOrigin)\n\nfalse\n")
    }

    @Test(arguments: ["https://other.example/team/tools", "https://taps.example/team/other"])
    func refusesDifferentEffectiveOrigin(_ origin: String) async throws {
        await #expect(throws: MacOSHomebrewProcessError.exitedNonZero) {
            _ = try await launchTap(effectiveOrigin: origin)
        }
    }

    private let admittedOrigin = "https://taps.example/team/tools"

    private func launchTap(effectiveOrigin: String? = nil) async throws -> String {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "home")
        let bin = root.appending(path: "bin")
        let library = root.appending(path: "Library/Homebrew")
        let utils = library.appending(path: "utils")
        for directory in [home, bin, utils] {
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

        var environment = HomebrewProcessEnvironment.make(
            accountName: NSUserName(), homeDirectory: home.path, temporaryDirectory: root.path
        )
        environment.merge(TapOperationExecutor.publicGitEnvironment) { _, git in git }
        environment["HOMEBREW_FIXTURE_ORIGIN"] = effectiveOrigin
        let executor = POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: launcher.path))
        defer {
            if let effectiveOrigin {
                // A bootstrap error must not count as an origin refusal.
                let probe = try? String(contentsOf: home.appending(path: "offline-origin"), encoding: .utf8)
                #expect(probe == "\(admittedOrigin)\n\(effectiveOrigin)\n")
                #expect(!FileManager.default.fileExists(atPath: home.appending(path: "install-started").path))
            }
        }
        let output = try await executor.execute(
            specification: HomebrewProcessSpecification(tapName: "team/tools", remote: admittedOrigin),
            environment: environment
        )
        return try #require(String(bytes: output, encoding: .utf8))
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
      end
    end
    """#
