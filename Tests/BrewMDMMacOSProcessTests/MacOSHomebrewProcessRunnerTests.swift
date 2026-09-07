import Foundation
import Darwin
import Testing
@testable import BrewMDMMacOSProcess

@Test("runner returns bounded executor stdout")
func runnerReturnsExecutorStdout() async throws {
    let executor = RecordingHomebrewProcessExecutor(stdout: Data("Homebrew 5.0.0\n".utf8))
    let runner = packageRunner(executor: executor)

    let output = try await runner.run(.version)

    #expect(output.stdout == Data("Homebrew 5.0.0\n".utf8))
    #expect(await executor.arguments == [["--version"]])
    #expect(await executor.environments.count == 1)
    #expect(await executor.environments[0]["HOMEBREW_NO_AUTO_UPDATE"] == "1")
    #expect(await executor.environments[0]["PATH"] == "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")
}

@Test("runner uses the fixed greedy outdated registration")
func runnerCollectsGreedyOutdated() async throws {
    let executor = RecordingHomebrewProcessExecutor(stdout: Data("{}".utf8))
    let runner = packageRunner(executor: executor)

    _ = try await runner.collectGreedyOutdated()

    #expect(await executor.arguments == [["outdated", "--json=v2", "--greedy"]])
}

@Test("formula state and metadata processes use the package-specific HOME")
func formulaStateAndMetadataProcessesUsePackageHome() async throws {
    let parent = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: parent) }
    let executor = RecordingHomebrewProcessExecutor(stdout: Data())
    let runner = MacOSHomebrewProcessRunner(
        executor: executor,
        makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: parent.path) }
    )

    _ = try await runner.run(.inventory)
    _ = try await runner.run(.formulaMetadata(["homebrew/core/example"]))

    let environments = await executor.environments
    #expect(environments.count == 2)
    for environment in environments {
        let home = try #require(environment["HOME"])
        #expect(home.hasPrefix(parent.path + "/"))
        #expect(environment["HOMEBREW_USER_CONFIG_HOME"] == home)
        #expect(environment["HOMEBREW_CACHE"] != home + "/Library/Caches/Homebrew")
        #expect(environment["HOMEBREW_LOGS"] != home + "/Library/Logs/Homebrew")
        #expect(environment["GIT_CONFIG_GLOBAL"] == "/dev/null")
        #expect(environment["GIT_CONFIG_NOSYSTEM"] == "1")
        #expect(environment["GIT_TERMINAL_PROMPT"] == "0")
        #expect(environment["XDG_CACHE_HOME"] == home)
        #expect(environment["XDG_CONFIG_HOME"] == home)
        #expect(environment["XDG_DATA_HOME"] == home)
        #expect(environment["XDG_STATE_HOME"] == home)
    }
}

@Test("runner rejects noncanonical formula metadata identities before process execution")
func runnerRejectsInvalidFormulaMetadataIdentities() async throws {
    let executor = RecordingHomebrewProcessExecutor(stdout: Data())
    let runner = packageRunner(executor: executor)

    await #expect(throws: MacOSHomebrewProcessError.launchFailed) {
        try await runner.run(.formulaMetadata(["--installed"]))
    }

    let arguments = await executor.arguments
    #expect(arguments.isEmpty)
}

@Test("tap HOME rejects a pathname swap before spawn")
func tapHomeRejectsPathSwapBeforeSpawn() throws {
    // Catches a check-then-use implementation that validates an empty home
    // by path, then permits a symlink or replacement at process spawn.
    let parent = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: parent) }
    let home = try TapExecutionHome(parentPath: parent.path)
    #expect(rmdir(home.path) == 0)
    #expect(symlink(parent.path, home.path) == 0)
    #expect(throws: MacOSHomebrewProcessError.launchFailed) {
        try home.validateImmediatelyBeforeSpawn()
    }
}

@Test("package HOME rejects a pathname swap before spawn")
func packageHomeRejectsPathSwapBeforeSpawn() throws {
    let parent = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: parent) }
    let home = try HomebrewPackageExecutionHome(parentPath: parent.path)
    #expect(rmdir(home.path) == 0)
    #expect(symlink(parent.path, home.path) == 0)
    #expect(throws: MacOSHomebrewProcessError.launchFailed) {
        try home.validateImmediatelyBeforeSpawn()
    }
}

@Test("tap HOME rejects replacement of its parent pathname before spawn")
func tapHomeRejectsParentPathReplacementBeforeSpawn() throws {
    let base = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    let parent = base.appending(path: "parent")
    let displaced = base.appending(path: "displaced")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: base) }

    let home = try TapExecutionHome(parentPath: parent.path)
    #expect(rename(parent.path, displaced.path) == 0)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])

    #expect(throws: MacOSHomebrewProcessError.launchFailed) {
        try home.validateImmediatelyBeforeSpawn()
    }
}

@Test("package HOME rejects replacement of its parent pathname before spawn")
func packageHomeRejectsParentPathReplacementBeforeSpawn() throws {
    let base = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    let parent = base.appending(path: "parent")
    let displaced = base.appending(path: "displaced")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: base) }

    let home = try HomebrewPackageExecutionHome(parentPath: parent.path)
    #expect(rename(parent.path, displaced.path) == 0)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])

    #expect(throws: MacOSHomebrewProcessError.launchFailed) {
        try home.validateImmediatelyBeforeSpawn()
    }
}

@Test("package HOME is initially empty owner-only and removed after execution")
func packageHomeIsNonpersistentAndOwnerOnly() throws {
    let parent = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: parent) }
    var path: String?
    do {
        let home = try HomebrewPackageExecutionHome(parentPath: parent.path)
        path = home.path
        try home.validateImmediatelyBeforeSpawn()
        var status = stat()
        #expect(lstat(home.path, &status) == 0)
        #expect((status.st_mode & 0o7777) == S_IRWXU)
    }
    #expect(path.map { !FileManager.default.fileExists(atPath: $0) } == true)
}

@Test("tap HOME is initially empty and owner-only")
func tapHomeIsInitiallyEmptyAndOwnerOnly() throws {
    // Catches accepting a pre-populated home, which could carry configuration
    // or ambient credential state into a public tap process.
    let parent = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: parent) }
    let home = try TapExecutionHome(parentPath: parent.path)
    try home.validateImmediatelyBeforeSpawn()
    var status = stat()
    #expect(lstat(home.path, &status) == 0)
    #expect((status.st_mode & 0o7777) == S_IRWXU)
}

@Test("tap HOME refuses an untrusted parent")
func tapHomeRejectsUntrustedParent() throws {
    // Catches accepting a world-searchable parent that permits a competing
    // filesystem actor to substitute an otherwise valid child directory.
    let parent = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o755])
    defer { try? FileManager.default.removeItem(at: parent) }
    #expect(throws: MacOSHomebrewProcessError.launchFailed) {
        _ = try TapExecutionHome(parentPath: parent.path)
    }
}

@Test(
    "native fixed Homebrew version command succeeds",
    .enabled(if: ProcessInfo.processInfo.environment["BREWMDM_RUN_NATIVE_HOMEBREW_TEST"] == "1")
)
func nativeHomebrewVersionCommandSucceeds() async throws {
    let output = try await MacOSHomebrewProcessRunner().run(.version)

    #expect(output.stdout.starts(with: Data("Homebrew ".utf8)))
    #expect(output.stdout.count <= 64 * 1024)
}

private actor RecordingHomebrewProcessExecutor: HomebrewProcessExecuting {
    private let stdout: Data
    private(set) var arguments: [[String]] = []
    private(set) var environments: [[String: String]] = []

    init(stdout: Data) {
        self.stdout = stdout
    }

    func execute(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) async throws -> Data {
        arguments.append(specification.arguments)
        environments.append(environment)
        return stdout
    }
}

private func packageRunner(executor: any HomebrewProcessExecuting) -> MacOSHomebrewProcessRunner {
    return MacOSHomebrewProcessRunner(
        executor: executor,
        makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: NSTemporaryDirectory()) }
    )
}
