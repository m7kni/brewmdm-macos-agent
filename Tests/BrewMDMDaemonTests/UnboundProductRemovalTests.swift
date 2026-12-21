import Darwin
import Foundation
import Synchronization
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMServiceLifecycle

@Suite("Unbound product removal")
struct UnboundProductRemovalTests {
    @Test("the packaged uninstall command waits for final directory agreement before forgetting its receipt")
    func unboundProductRemovalWaitsForFinalReadback() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = root.appendingPathComponent("Library/Application Support/BrewMDM")
        try files.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let script = support.appendingPathComponent("brewmdm-uninstall")
        let executable = support.appendingPathComponent("brewmdm-install-lifecycle")
        try stagedScript().write(to: script, atomically: true, encoding: .utf8)
        let account = DelayedDirectoryAccount()
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let stages = BrewMDMInstallLifecycleStageRecorder()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: account,
            ownershipSystem: LifecycleOwnershipSystemFixture(),
            stateStore: state,
            stageRecorder: stages
        )
        try StagedLifecycle.run(root: root, executable: executable, arguments: [script.path], command: .uninstall) {
            do {
                try lifecycle.uninstall()
                return 0
            } catch {
                #expect(stages.stage == .serviceAccountRemoval)
                #expect(error as? BrewMDMServiceAccountLifecycleError == .readbackFailed)
                return EX_SOFTWARE
            }
        }
        let forgotten = files.fileExists(atPath: root.appendingPathComponent("forgotten").path)
        #expect(forgotten == state.isAbsent)
        #expect(forgotten == account.verified)
        #expect(files.fileExists(atPath: executable.path) == !forgotten)
        #expect(files.fileExists(atPath: script.path) == !forgotten)
        #expect(account.deletions == ["home", "user", "group"])
        #expect(forgotten, "product uninstall retained its receipt after service-account-removal readback")
    }
}

enum StagedLifecycle {
    @discardableResult
    static func run(
        root: URL, executable: URL, arguments: [String], command: BrewMDMInstallLifecycleCommand,
        operation: () -> Int32
    ) throws -> Int32 {
        let files = FileManager.default
        // Transport only: the child forwards its argv and exits with the Swift
        // operation's result. It cannot select success or simulate a deletion.
        let bridge = #"""
        #!/bin/sh
        set -eu
        printf '%s\n' "$@"
        IFS= read -r result || exit 71
        exit "$result"
        """#
        try bridge.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let request = Pipe()
        let reply = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = arguments
        child.currentDirectoryURL = root
        child.environment = ["PATH": "/usr/bin:/bin"]
        child.standardOutput = request
        child.standardInput = reply
        let finished = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in finished.signal() }
        try child.run()
        defer {
            try? reply.fileHandleForWriting.close()
            if child.isRunning { child.terminate() }
        }
        let reader = request.fileHandleForReading
        var event = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&event, 1, 10_000)
        try #require(ready == 1)
        let input = try #require(String(data: reader.availableData, encoding: .utf8))
        let forwarded = input.split(separator: "\n").map(String.init)
        try #require(BrewMDMInstallLifecycleCommand.parse(forwarded) == command)
        let status = operation()
        try reply.fileHandleForWriting.write(contentsOf: Data("\(status)\n".utf8))
        try reply.fileHandleForWriting.close()
        try #require(finished.wait(timeout: .now() + 10) == .success)
        #expect(child.terminationReason == .exit)
        #expect(child.terminationStatus == status)
        return child.terminationStatus
    }
}

extension UnboundProductRemovalTests {
    // Stage the product template into a scratch tree. Replace only the host
    // tools and absolute paths, not the lifecycle call or its exit handling.
    private func stagedScript() throws -> String {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Installer/brewmdm-uninstall")
        var body = try String(contentsOf: source, encoding: .utf8)
        for prefix in ["/Library/", "/Applications/", "/private/var/db/", "/usr/local/"] {
            body = body.replacingOccurrences(of: prefix, with: "." + prefix)
        }
        for (tool, replacement) in [
            ("__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__", "uk.brewmdm"),
            ("/bin/launchctl", "launch_fixture"), ("/usr/bin/id", "identity_fixture"),
            ("/usr/bin/pgrep", "false"), ("/usr/bin/stat -f '%u' /dev/console", "echo 0"),
            ("/usr/sbin/pkgutil", "receipt_fixture"), ("/bin/rmdir", "true"), ("/bin/rm", "remove_fixture"),
        ] {
            body = body.replacingOccurrences(of: tool, with: replacement)
        }
        let host = #"""
        launch_fixture() { return 113; }
        identity_fixture() { echo 0; }
        receipt_fixture() {
            [ "$2" = uk.brewmdm.agent.test ] || return 64
            case "$1" in
                --pkg-info) [ ! -f forgotten ] ;;
                --forget) : > forgotten ;;
                *) return 64 ;;
            esac
        }
        remove_fixture() {
            case "$3" in
                './Library/Application Support/BrewMDM/brewmdm-install-lifecycle'|\
                './Library/Application Support/BrewMDM/brewmdm-uninstall') /bin/rm -f -- "$3" ;;
            esac
        }
        """#
        return host + "\n" + body
    }
}

private final class DelayedDirectoryAccount: BrewMDMServiceAccountSystem {
    private struct Directory: Sendable {
        var state = BrewMDMServiceAccountRemovalState.exact(userID: 502, groupID: 702, homePresent: true)
        var staleDirectoryReads = 2
        var deletions: [String] = []
        var verified = false
    }

    private let directory = Mutex(Directory())
    private var state: BrewMDMServiceAccountRemovalState { directory.withLock { $0.state } }
    var deletions: [String] { directory.withLock { $0.deletions } }
    var verified: Bool { directory.withLock { $0.verified } }

    func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState {
        BrewMDMServiceAccountInspection.state(removalState: state, isInterruptedCreation: { false })
    }

    func createBrewMDMServiceAccount() throws -> BrewMDMServiceAccountCreationReceipt {
        throw BrewMDMServiceAccountLifecycleError.creationFailed
    }

    func removeBrewMDMServiceAccountIfExact() throws {
        try BrewMDMServiceAccountRemoval.perform(
            inspectState: { self.state },
            removeHomeDirectory: { user, group in
                self.directory.withLock {
                    $0.deletions.append("home")
                    $0.state = .exact(userID: user, groupID: group, homePresent: false)
                }
            },
            removeUserRecord: { _, group in
                self.directory.withLock {
                    $0.deletions.append("user")
                    $0.state = .exactGroupOnly(groupID: group)
                }
            },
            removeGroupRecord: { _ in
                self.directory.withLock {
                    $0.deletions.append("group")
                    $0.state = .absent
                }
            },
            verifyAbsent: {
                // POSIX already reports absence. The independent directory
                // still returns the group on the first two whole-state reads.
                try self.directory.withLock {
                    guard $0.state == .absent, $0.staleDirectoryReads == 0 else {
                        $0.staleDirectoryReads -= 1
                        throw BrewMDMServiceAccountLifecycleError.readbackFailed
                    }
                    $0.verified = true
                }
            }
        )
    }
}
