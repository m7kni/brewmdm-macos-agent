import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite struct ManagedLocalBrewRefreshTests {
    @Test func denyProjectionUsesNativeTokensAndRefusesNoncanonicalIdentities() throws {
        let projection = try #require(HomebrewLocalUpdateDenyProjection(
            prohibitedFormulae: ["homebrew/core/fixture-tool", "fixture-org/tools/fixture-lib"],
            prohibitedCasks: ["homebrew/cask/fixture-app"]
        ))
        #expect(projection.formulae == "fixture-org/tools/fixture-lib fixture-tool")
        #expect(projection.casks == "fixture-app")
        #expect(HomebrewLocalUpdateDenyProjection(prohibitedFormulae: ["Fixture Tool"], prohibitedCasks: []) == nil)
        #expect(HomebrewLocalUpdateDenyProjection(
            prohibitedFormulae: ["homebrew/core/fixture-tool", "homebrew/core/fixture-tool"], prohibitedCasks: []
        ) == nil)
    }

    @Test func fixtureRefreshUsesFixedCommandAndLeavesAgentStateAlone() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let prefix = root.appendingPathComponent("prefix")
        let cache = root.appendingPathComponent("Library/Caches/Homebrew")
        let homes = root.appendingPathComponent("package-homes")
        let sentinels = try ["policy", "daemon-state", "launchd", "sibling"].map { name in
            try Self.makeSentinel(name, under: root)
        }
        for directory in [prefix.appendingPathComponent("bin"), prefix.appendingPathComponent("etc/homebrew"), cache] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let brew = prefix.appendingPathComponent("bin/brew")
        // Offline child fixture for the runner boundary, not a Homebrew emulator.
        try Self.writeExecutableFixture(to: brew)
        let systemFile = root.appendingPathComponent("brew.env")
        let prefixFile = prefix.appendingPathComponent("etc/homebrew/brew.env")
        let check = HomebrewMirrorBrewEnvironmentCheck(locations: .init(
            systemFile: systemFile.path, prefix: prefix.path,
            usrLocalBrew: root.appendingPathComponent("other-brew").path
        ), reporter: DiscardingBrewEnvironmentRefusals())
        let executor = POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: brew.path))
        let runner = MacOSHomebrewProcessRunner(
            executor: executor, makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: homes.path) },
            localUpdateService: { .init(name: "fixture-service", homeDirectory: root.path) }, brewEnvironment: check
        )
        let launch = try #require(HomebrewLocalUpdateDenyProjection(
            prohibitedFormulae: ["homebrew/core/fixture-tool"],
            prohibitedCasks: ["homebrew/cask/fixture-app"]
        ))
        let prefixWrite = prefix.appendingPathComponent("refresh-marker")
        let cacheWrite = cache.appendingPathComponent("refresh-marker")
        // A launch with either native deny list replaced must never start.
        let overrides = [
            (systemFile, "HOMEBREW_FORBIDDEN_FORMULAE=\n"),
            (prefixFile, "HOMEBREW_FORBIDDEN_CASKS=fixture-other\n"),
        ]
        for (file, contents) in overrides {
            try contents.write(to: file, atomically: true, encoding: .utf8)
            await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
                try await runner.runLocalUpdate(deny: launch)
            }
            #expect(!FileManager.default.fileExists(atPath: prefixWrite.path))
            #expect(!FileManager.default.fileExists(atPath: cacheWrite.path))
            try FileManager.default.removeItem(at: file)
        }
        let unavailable = MacOSHomebrewProcessRunner(
            executor: executor, makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: homes.path) },
            networkBoundary: UnavailableBoundary(),
            localUpdateService: { .init(name: "fixture-service", homeDirectory: root.path) }, brewEnvironment: check
        )
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
            try await unavailable.runLocalUpdate(deny: launch)
        }
        #expect(!FileManager.default.fileExists(atPath: prefixWrite.path))
        #expect(!FileManager.default.fileExists(atPath: cacheWrite.path))

        // An exact repeat changes nothing and must not deny an otherwise eligible launch.
        try "HOMEBREW_FORBIDDEN_CASKS=fixture-app\n".write(to: prefixFile, atomically: true, encoding: .utf8)
        try await runner.runLocalUpdate(deny: launch)
        #expect(try String(contentsOf: prefixWrite, encoding: .utf8) == "updated\n")
        #expect(try String(contentsOf: cacheWrite, encoding: .utf8) == "updated\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: homes.path).isEmpty)
        for sentinel in sentinels {
            #expect(try Self.snapshot(sentinel.path) == sentinel.before)
        }
    }

    @Test func localUpdateAllowsOutputAbove64KiB() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let prefix = root.appendingPathComponent("prefix")
        let cache = root.appendingPathComponent("Library/Caches/Homebrew")
        let homes = root.appendingPathComponent("package-homes")
        for directory in [prefix.appendingPathComponent("bin"), prefix.appendingPathComponent("etc/homebrew"), cache] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let brew = prefix.appendingPathComponent("bin/brew")
        try Self.writeVerboseExecutableFixture(to: brew)
        let check = HomebrewMirrorBrewEnvironmentCheck(locations: .init(
            systemFile: root.appendingPathComponent("brew.env").path,
            prefix: prefix.path,
            usrLocalBrew: root.appendingPathComponent("other-brew").path
        ), reporter: DiscardingBrewEnvironmentRefusals())
        let executor = POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: brew.path))
        let runner = MacOSHomebrewProcessRunner(
            executor: executor,
            makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: homes.path) },
            localUpdateService: { .init(name: "fixture-service", homeDirectory: root.path) },
            brewEnvironment: check
        )
        let launch = try #require(HomebrewLocalUpdateDenyProjection(prohibitedFormulae: [], prohibitedCasks: []))

        try await runner.runLocalUpdate(deny: launch)
        let prefixWrite = prefix.appendingPathComponent("refresh-marker")
        #expect(try String(contentsOf: prefixWrite, encoding: .utf8) == "updated\n")
    }

    @Test func localUpdatePermitsManagedAttestations() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let prefix = root.appendingPathComponent("prefix")
        let cache = root.appendingPathComponent("Library/Caches/Homebrew")
        let homes = root.appendingPathComponent("package-homes")
        for directory in [prefix.appendingPathComponent("bin"), prefix.appendingPathComponent("etc/homebrew"), cache] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let brew = prefix.appendingPathComponent("bin/brew")
        try Self.writeAttestationExecutableFixture(to: brew)
        let prefixFile = prefix.appendingPathComponent("etc/homebrew/brew.env")
        let check = HomebrewMirrorBrewEnvironmentCheck(locations: .init(
            systemFile: root.appendingPathComponent("brew.env").path,
            prefix: prefix.path,
            usrLocalBrew: root.appendingPathComponent("other-brew").path
        ), reporter: DiscardingBrewEnvironmentRefusals())
        let executor = POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: brew.path))
        let runner = MacOSHomebrewProcessRunner(
            executor: executor,
            makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: homes.path) },
            tapManagedConfiguration: FixedManagedConfiguration(values: ["HOMEBREW_VERIFY_ATTESTATIONS": "1"]),
            localUpdateService: { .init(name: "fixture-service", homeDirectory: root.path) },
            brewEnvironment: check
        )
        let launch = try #require(HomebrewLocalUpdateDenyProjection(prohibitedFormulae: [], prohibitedCasks: []))
        let prefixWrite = prefix.appendingPathComponent("refresh-marker")

        // A local brew.env must not weaken the managed attestation setting.
        try "HOMEBREW_VERIFY_ATTESTATIONS=\n".write(to: prefixFile, atomically: true, encoding: .utf8)
        await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
            try await runner.runLocalUpdate(deny: launch)
        }
        #expect(!FileManager.default.fileExists(atPath: prefixWrite.path))

        try "HOMEBREW_VERIFY_ATTESTATIONS=1\n".write(to: prefixFile, atomically: true, encoding: .utf8)
        try await runner.runLocalUpdate(deny: launch)
        #expect(try String(contentsOf: prefixWrite, encoding: .utf8) == "updated\n")
    }

    private struct FixedManagedConfiguration: HomebrewManagedConfigurationReading {
        let values: [String: String]
        func managedEnvironment() throws -> [String: String] { values }
    }

    private struct DiscardingBrewEnvironmentRefusals: HomebrewBrewEnvironmentRefusalReporting {
        func report(_: HomebrewMirrorBrewEnvironment.Refusal) {}
    }

    private struct UnavailableBoundary: HomebrewNetworkBoundaryResolving {
        func resolve() -> HomebrewNetworkBoundary { .unavailable }
    }

    private struct Snapshot: Equatable {
        let content: Data
        let owner: uid_t
        let group: gid_t
        let mode: mode_t
        let links: nlink_t
        let inode: ino_t
    }

    private static func snapshot(_ path: URL) throws -> Snapshot {
        var status = stat()
        try #require(lstat(path.path, &status) == 0)
        return .init(
            content: try Data(contentsOf: path), owner: status.st_uid, group: status.st_gid,
            mode: status.st_mode, links: status.st_nlink, inode: status.st_ino
        )
    }

    private static func makeSentinel(_ name: String, under root: URL) throws -> (path: URL, before: Snapshot) {
        let path = root.appendingPathComponent(name)
        try "fixture-\(name)\n".write(to: path, atomically: true, encoding: .utf8)
        return (path, try snapshot(path))
    }

    private static func writeExecutableFixture(to path: URL) throws {
        let script = """
            #!/bin/sh
            set -eu
            test "$#" = 1
            test "$1" = update
            test "$(/usr/bin/id -u)" -ne 0
            test "$HOMEBREW_NO_SUDO" = 1
            test "$HOMEBREW_FORBIDDEN_FORMULAE" = fixture-tool
            test "$HOMEBREW_FORBIDDEN_CASKS" = fixture-app
            test "$TMPDIR" = "$HOME"
            test "${HOME%/*}" = "${HOMEBREW_CACHE%/Library/Caches/Homebrew}/package-homes"
            test "$HOMEBREW_LOGS" = "$HOMEBREW_CACHE/logs"
            printf 'updated\\n' > "${0%/bin/brew}/refresh-marker"
            printf 'updated\\n' > "$HOMEBREW_CACHE/refresh-marker"
            """ + "\n"
        try script.write(to: path, atomically: true, encoding: .utf8)
        try #require(chmod(path.path, 0o700) == 0)
    }

    private static func writeVerboseExecutableFixture(to path: URL) throws {
        let script = """
            #!/bin/sh
            set -eu
            test "$#" = 1
            test "$1" = update
            line='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
            count=0
            while [ "$count" -lt 1024 ]; do
                printf '%s\\n' "$line"
                count=$((count + 1))
            done
            printf 'updated\\n' > "${0%/bin/brew}/refresh-marker"
            """ + "\n"
        try script.write(to: path, atomically: true, encoding: .utf8)
        try #require(chmod(path.path, 0o700) == 0)
    }

    private static func writeAttestationExecutableFixture(to path: URL) throws {
        let script = """
            #!/bin/sh
            set -eu
            test "$#" = 1
            test "$1" = update
            test "$HOMEBREW_VERIFY_ATTESTATIONS" = 1
            printf 'updated\\n' > "${0%/bin/brew}/refresh-marker"
            """ + "\n"
        try script.write(to: path, atomically: true, encoding: .utf8)
        try #require(chmod(path.path, 0o700) == 0)
    }
}
