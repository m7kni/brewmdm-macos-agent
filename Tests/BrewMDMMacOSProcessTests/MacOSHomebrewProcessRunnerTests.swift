import Foundation
import BrewMDMProtocol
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

@Test("package HOME refuses an untrusted parent")
func packageHomeRejectsUntrustedParent() throws {
    let parent = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o755])
    defer { try? FileManager.default.removeItem(at: parent) }
    #expect(throws: MacOSHomebrewProcessError.launchFailed) {
        _ = try HomebrewPackageExecutionHome(parentPath: parent.path)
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

@Test("fixed spawner includes setup mutation in the launch pre-image")
func fixedSpawnerSetupMutationIsNotAttributedToNoOpChild() async throws {
    let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/latest")
    let observer = LaunchBoundaryObserver()
    let spawner = FixedHomebrewProcessSpawner(
        executablePath: "/usr/bin/true",
        beforeLaunchObservation: { observer.replace(with: Data("setup".utf8)) }
    )
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let request = HomebrewGreedyCaskArtifactLaunchObservationRequest(target: target, observer: observer)

    let result = await executor.executeCapturing(
        specification: HomebrewProcessSpecification(command: .version),
        environment: [:], redactionValues: [], launchObservation: request
    )

    #expect(result.capture.succeeded)
    #expect(result.greedyCaskArtifactWitness == HomebrewGreedyCaskArtifactWitness.unchanged(sha256: Data("setup".utf8)))
}

@Test("child mutation after fixed-spawner launch is classified as changed")
func fixedSpawnerChildMutationIsObservedAfterReap() async throws {
    let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/latest")
    let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("before".utf8).write(to: file)
    let observer = FileLaunchBoundaryObserver(file: file)
    let spawner = FixedHomebrewProcessSpawner(executablePath: "/bin/sh")
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let request = HomebrewGreedyCaskArtifactLaunchObservationRequest(target: target, observer: observer)
    let command = "/usr/bin/printf after > '" + file.path + "'"

    let result = await executor.executeCapturing(
        specification: HomebrewProcessSpecification(testArguments: ["-c", command]),
        environment: [:], redactionValues: [], launchObservation: request
    )

    #expect(result.capture.succeeded)
    guard case let .changed(preSHA256, postSHA256) = result.greedyCaskArtifactWitness else {
        Issue.record("expected a child-attributed changed witness")
        return
    }
    #expect(preSHA256 != postSHA256)
}

@Test("nonzero terminal completion precedes the terminal witness observation")
func fixedSpawnerTakesTerminalWitnessAfterNonzeroCompletion() async throws {
    let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/latest")
    let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("before".utf8).write(to: file)
    let observer = FileLaunchBoundaryObserver(file: file)
    let spawner = FixedHomebrewProcessSpawner(executablePath: "/bin/sh")
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let request = HomebrewGreedyCaskArtifactLaunchObservationRequest(target: target, observer: observer)
    let command = "/usr/bin/printf reaped > " + file.path + "; exit 1"

    let result = await executor.executeCapturing(
        specification: HomebrewProcessSpecification(testArguments: ["-c", command]),
        environment: [:], redactionValues: [], launchObservation: request
    )

    #expect(!result.capture.succeeded)
    #expect(result.greedyCaskArtifactWitness == .unavailable)
    #expect(try Data(contentsOf: file) == Data("reaped".utf8))
}

@Test("terminate-and-reap completes before the terminal witness observation")
func fixedSpawnerTakesTerminalWitnessAfterTerminateAndReap() async throws {
    let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/latest")
    let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("before".utf8).write(to: file)
    let observer = ReapCheckingLaunchBoundaryObserver(file: file)
    let spawner = FixedHomebrewProcessSpawner(executablePath: "/bin/sh")
    let executor = POSIXHomebrewProcessExecutor(spawner: spawner)
    let request = HomebrewGreedyCaskArtifactLaunchObservationRequest(target: target, observer: observer)
    let command = "/usr/bin/printf pid:%d \"$$\" > " + file.path + "; exec /bin/sleep 30"

    let result = await executor.executeCapturing(
        specification: HomebrewProcessSpecification(testArguments: ["-c", command], timeout: .seconds(1)),
        environment: [:], redactionValues: [], launchObservation: request
    )

    #expect(!result.capture.succeeded)
    #expect(result.greedyCaskArtifactWitness == .unavailable)
    #expect(observer.observedPostReap)
}

@Test("pre-observation failure is unavailable and never succeeds")
func fixedSpawnerPreObservationFailureIsUnavailable() async {
    let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/latest")
    let executor = POSIXHomebrewProcessExecutor(
        spawner: FixedHomebrewProcessSpawner(executablePath: "/usr/bin/true")
    )
    let request = HomebrewGreedyCaskArtifactLaunchObservationRequest(
        target: target, observer: AlwaysUnavailableLaunchBoundaryObserver()
    )

    let result = await executor.executeCapturing(
        specification: HomebrewProcessSpecification(command: .version),
        environment: [:], redactionValues: [], launchObservation: request
    )

    #expect(result.capture.succeeded)
    #expect(result.greedyCaskArtifactWitness == .unavailable)
}

@Test("spawn failure is unavailable and never succeeds")
func fixedSpawnerSpawnFailureIsUnavailable() async {
    let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/latest")
    let executor = POSIXHomebrewProcessExecutor(
        spawner: FixedHomebrewProcessSpawner(executablePath: "/missing/brewmdm-test-command")
    )
    let request = HomebrewGreedyCaskArtifactLaunchObservationRequest(
        target: target, observer: LaunchBoundaryObserver()
    )

    let result = await executor.executeCapturing(
        specification: HomebrewProcessSpecification(command: .version),
        environment: [:], redactionValues: [], launchObservation: request
    )

    #expect(!result.capture.succeeded)
    #expect(result.greedyCaskArtifactWitness == .unavailable)
}

@Test("post-observation failure is unavailable and never succeeds")
func fixedSpawnerPostObservationFailureIsUnavailable() async {
    let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/latest")
    let executor = POSIXHomebrewProcessExecutor(
        spawner: FixedHomebrewProcessSpawner(executablePath: "/usr/bin/true")
    )
    let request = HomebrewGreedyCaskArtifactLaunchObservationRequest(
        target: target,
        observer: SequencedLaunchBoundaryObserver([.available(Data("before".utf8)), .unavailable])
    )

    let result = await executor.executeCapturing(
        specification: HomebrewProcessSpecification(command: .version),
        environment: [:], redactionValues: [], launchObservation: request
    )

    #expect(result.capture.succeeded)
    #expect(result.greedyCaskArtifactWitness == .unavailable)
}

private final class FileLaunchBoundaryObserver: @unchecked Sendable, HomebrewGreedyCaskArtifactObserving {
    private let file: URL
    init(file: URL) { self.file = file }
    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        guard let data = try? Data(contentsOf: file) else { return .unavailable }
        return .available(data)
    }
}

private final class LaunchBoundaryObserver: @unchecked Sendable, HomebrewGreedyCaskArtifactObserving {
    private let lock = NSLock()
    private var bytes = Data("initial".utf8)

    func replace(with value: Data) { lock.withLock { bytes = value } }

    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        lock.withLock { .available(bytes) }
    }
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

private final class ReapCheckingLaunchBoundaryObserver: @unchecked Sendable,
    HomebrewGreedyCaskArtifactObserving
{
    private let file: URL
    private let lock = NSLock()
    private var didObservePostReap = false

    init(file: URL) { self.file = file }

    var observedPostReap: Bool { lock.withLock { didObservePostReap } }

    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        guard let data = try? Data(contentsOf: file),
              let marker = String(data: data, encoding: .utf8),
              marker.hasPrefix("pid:"),
              let pid = pid_t(marker.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            return (try? Data(contentsOf: file)).map(HomebrewGreedyCaskArtifactObservation.available)
                ?? .unavailable
        }
        errno = 0
        guard kill(pid, 0) == -1, errno == ESRCH else { return .unavailable }
        lock.withLock { didObservePostReap = true }
        return .available(data)
    }
}

private struct AlwaysUnavailableLaunchBoundaryObserver: HomebrewGreedyCaskArtifactObserving {
    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation { .unavailable }
}

private final class SequencedLaunchBoundaryObserver: @unchecked Sendable, HomebrewGreedyCaskArtifactObserving {
    private let lock = NSLock()
    private var values: [HomebrewGreedyCaskArtifactObservation]

    init(_ values: [HomebrewGreedyCaskArtifactObservation]) { self.values = values }

    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        lock.withLock { values.removeFirst() }
    }
}
