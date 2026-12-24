import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMScriptRunner

@Test("a launchd query that spends the stop budget cannot dispatch a late bootout")
func reloadAfterQueryTimeout() throws {
    // Foundation leaves /var in the path, which is a symbolic link the runner refuses.
    let temporary = try #require(Darwin.realpath(NSTemporaryDirectory(), nil))
    defer { free(temporary) }
    let root = URL(filePath: String(cString: temporary)).appending(path: UUID().uuidString)
    let owner = ScriptRunnerOwner(userID: geteuid(), groupID: getegid())
    let directory = try ScriptRunnerDirectory.opened(path: root.path, owner: owner, mode: 0o700)
    defer { try? FileManager.default.removeItem(at: root) }
    let calls = Mutex([String]())
    let reload = ScriptRunnerReload(
        label: "test.scripts", propertyListPath: "/nonexistent/test.scripts.plist",
        launchctl: { arguments, deadline in
            calls.withLock { $0.append(arguments[0]) }
            if arguments[0] == "print" {
                while DispatchTime.now().uptimeNanoseconds < deadline { usleep(1_000) }
                return nil
            }
            return 0
        },
        limitNanoseconds: 20_000_000
    )
    #expect(reload.run(in: directory) == EXIT_SUCCESS)
    #expect(calls.withLock { $0 } == ["print", "bootstrap"])
}
