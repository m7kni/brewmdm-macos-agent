import Foundation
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
