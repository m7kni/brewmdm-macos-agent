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
            "ruby", "--", "-e", TapGitBoundary.program, "acme/tools", "https://github.com/acme/homebrew-tools",
        ])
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

    @Test("tap repository paths count every slash before a combining mark")
    func tapPathSeparators() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let configuration = TapRepositoryConfiguration(tapsRoot: root.path)
        #expect(throws: MacOSHomebrewProcessError.launchFailed) {
            try configuration.validate(tapName: "example/tools/\u{301}extra")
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
