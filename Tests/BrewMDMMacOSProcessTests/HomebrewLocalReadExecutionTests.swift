import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Suite("local Homebrew read execution")
struct HomebrewLocalReadExecutionTests {
    @Test("a failing read keeps standard output and status, drops standard error and never auto-updates")
    func keepsOutputAndStatus() async throws {
        let script = NSTemporaryDirectory() + "brewmdm-local-read-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: script) }
        let body = """
            #!/bin/sh
            printf '%s\\n' "$@" "auto-update-off=$HOMEBREW_NO_AUTO_UPDATE"
            echo 'sudo chown -R user /opt/homebrew' >&2
            exit 1

            """
        try Data(body.utf8).write(to: URL(fileURLWithPath: script))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        let executor = MacOSHomebrewReadOnlyCommandExecutor(processExecutor: POSIXHomebrewProcessExecutor(
            spawner: FixedHomebrewProcessSpawner(executablePath: script)
        ))

        let output = try await executor.executeLocalRead(arguments: ["outdated", "fixture-tool"])

        #expect(output.exitStatus == 1)
        #expect(String(bytes: output.stdout, encoding: .utf8) == "outdated\nfixture-tool\nauto-update-off=1\n")
    }
}
