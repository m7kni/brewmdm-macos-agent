import Darwin
import Foundation
import Testing

@Suite("Fresh service account readback")
struct FreshServiceAccountReadbackTests {
    @Test("the lifecycle executable returns a complete read-only POSIX snapshot from a fresh process")
    func lifecycleExecutableReturnsFreshSnapshot() throws {
        let output = Pipe()
        let child = Process()
        child.executableURL = try #require(lifecycleExecutable())
        child.arguments = []
        child.environment = ["BREWMDM_INTERNAL_SERVICE_ACCOUNT_READBACK": "1"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in finished.signal() }

        try child.run()
        if finished.wait(timeout: .now() + 10) != .success {
            if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
            Issue.record("fresh service account readback child did not exit")
            return
        }
        try #require(
            child.terminationReason == .exit && child.terminationStatus == 0,
            "lifecycle executable did not return a fresh POSIX snapshot"
        )
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        let reply = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // Do not depend on whether the host has the service identity. Both
        // lookups must have an explicit result, including explicit absence.
        #expect(Set(reply.keys) == ["user", "group"])
    }

    private func lifecycleExecutable() -> URL? {
        var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        // SwiftPM puts the executable beside the test bundle, which on macOS
        // may contain the runner under Contents/MacOS.
        for _ in 0..<4 {
            let executable = directory.appendingPathComponent("brewmdm-install-lifecycle")
            if FileManager.default.isExecutableFile(atPath: executable.path) { return executable }
            directory.deleteLastPathComponent()
        }
        return nil
    }
}
