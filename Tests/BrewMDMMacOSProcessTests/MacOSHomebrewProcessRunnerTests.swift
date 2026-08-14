import Foundation
import Darwin
import Testing
@testable import BrewMDMMacOSProcess

@Test("runner returns bounded executor stdout")
func runnerReturnsExecutorStdout() async throws {
    let executor = RecordingHomebrewProcessExecutor(stdout: Data("Homebrew 5.0.0\n".utf8))
    let runner = MacOSHomebrewProcessRunner(executor: executor)

    let output = try await runner.run(.version)

    #expect(output.stdout == Data("Homebrew 5.0.0\n".utf8))
    #expect(await executor.arguments == [["--version"]])
    #expect(await executor.environments.count == 1)
    #expect(await executor.environments[0]["HOMEBREW_NO_AUTO_UPDATE"] == "1")
    #expect(await executor.environments[0]["PATH"] == "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")
}

@Test("runner rejects noncanonical formula metadata identities before process execution")
func runnerRejectsInvalidFormulaMetadataIdentities() async throws {
    let executor = RecordingHomebrewProcessExecutor(stdout: Data())
    let runner = MacOSHomebrewProcessRunner(executor: executor)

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
