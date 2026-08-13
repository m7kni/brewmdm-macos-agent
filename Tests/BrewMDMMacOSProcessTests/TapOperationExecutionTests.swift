import BrewMDMProtocol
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
