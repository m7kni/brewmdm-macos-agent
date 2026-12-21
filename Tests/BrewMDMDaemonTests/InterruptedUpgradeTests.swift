import Darwin
import Foundation
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMServiceLifecycle

@Suite("Upgrade after an interrupted unbound removal")
struct InterruptedUpgradeTests {
    enum Readback: CaseIterable, Sendable {
        case alreadyAbsent, afterGroupDelete, persistentDisagreement, conflictingIdentity
    }

    @Test("postinstall requires independent absence before recreating an owned account", arguments: Readback.allCases)
    func interruptedUpgrade(_ scenario: Readback) throws {
        let original = BrewMDMInstallState.fixture(
            createdAccount: true, prefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID
        )
        let state = LifecycleStateStoreFixture(state: original)
        let ownership = LifecycleOwnershipSystemFixture()
        let stages = BrewMDMInstallLifecycleStageRecorder()
        let account = LifecycleServiceSystemFixture(stateAfterRemovalFailure: .teardownInProgress)
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: account, ownershipSystem: ownership, stateStore: state, stageRecorder: stages
        )
        account.removalError = BrewMDMServiceAccountLifecycleError.readbackFailed
        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) { try lifecycle.uninstall() }
        try #require(stages.stage == .serviceAccountRemoval)
        try #require(!ownership.isMigrated && !state.isAbsent)
        account.removalError = nil

        // The install inspection still saw a partial account. By the time
        // removal independently inspects it, the last record may be gone.
        var deletions: [UInt32] = []
        var proofs = 0
        var pauses = 0
        account.removeRecords = {
            try BrewMDMServiceAccountRemoval.perform(
                inspectState: {
                    switch scenario {
                    case .afterGroupDelete: return .exactGroupOnly(groupID: 703)
                    case .conflictingIdentity: return .conflicting
                    case .alreadyAbsent, .persistentDisagreement: return .absent
                    }
                },
                removeHomeDirectory: { _, _ in Issue.record("home was already absent") },
                removeUserRecord: { _, _ in Issue.record("user was already absent") },
                removeGroupRecord: { deletions.append($0) },
                verifyAbsent: {
                    proofs += 1
                    // The independent directory view still returns the group.
                    guard proofs > 1, scenario != .persistentDisagreement else {
                        throw BrewMDMServiceAccountLifecycleError.readbackFailed
                    }
                },
                maximumAttempts: 3, pause: { pauses += 1 }
            )
        }
        let status = try postinstall {
            do {
                try lifecycle.install()
                return 0
            } catch {
                // An originating removal error, not a failed compensation
                // for an ownership migration or state write.
                #expect(!(error is BrewMDMInstallRollbackFailure))
                let message = BrewMDMInstallLifecycleFailureLog.message(
                    command: .install, stage: stages.stage, error: error
                )
                #expect(message == "event=install-lifecycle-failed command=install stage=service-account-removal "
                    + "error-type=BrewMDMServiceAccountLifecycleError error=readbackFailed")
                return EX_SOFTWARE
            }
        }
        #expect(try state.read() == original)
        #expect(deletions == (scenario == .afterGroupDelete ? [703] : []))
        switch scenario {
        case .alreadyAbsent, .afterGroupDelete:
            try #require(status == 0, "upgrade stopped at service-account-removal after transient absence disagreement")
            #expect(proofs == 2 && pauses == 1)
            #expect(account.createCalls == 1)
            #expect(try account.inspectBrewMDMServiceAccount() == .exact)
            #expect(ownership.isMigrated)
        case .persistentDisagreement, .conflictingIdentity:
            #expect(status == EX_SOFTWARE)
            #expect(proofs == (scenario == .persistentDisagreement ? 3 : 0))
            #expect(pauses == (scenario == .persistentDisagreement ? 2 : 0))
            #expect(account.createCalls == 0)
            #expect(ownership.applyCalls == 0)
            #expect(!ownership.isMigrated)
        }
        if scenario == .persistentDisagreement {
            // A later installer process sees agreement. It must be able to
            // reuse the retained snapshot without operator intervention.
            let settled = LifecycleServiceSystemFixture(initialState: .absent)
            try BrewMDMInstallLifecycle(
                serviceSystem: settled, ownershipSystem: ownership, stateStore: state
            ).install()
            #expect(try settled.inspectBrewMDMServiceAccount() == .exact)
            #expect(ownership.isMigrated)
            #expect(try state.read() == original)
        }
    }

    private func postinstall(operation: () -> Int32) throws -> Int32 {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = root.appendingPathComponent("Library/Application Support/BrewMDM")
        try files.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let executable = support.appendingPathComponent("brewmdm-install-lifecycle")
        let script = root.appendingPathComponent("postinstall")
        let receipt = root.appendingPathComponent("receipt")
        try "previous".write(to: receipt, atomically: true, encoding: .utf8)
        try stagedPostinstall().write(to: script, atomically: true, encoding: .utf8)
        // Model PackageKit's receipt commit separately from the already
        // replaced payload. The product script controls the exit status.
        let wrapper = #"/bin/sh ./postinstall package / / && printf updated > receipt"#
        let status = try StagedLifecycle.run(
            root: root, executable: executable, arguments: ["-c", wrapper], command: .install, operation: operation
        )
        #expect(try String(contentsOf: receipt, encoding: .utf8) == (status == 0 ? "updated" : "previous"))
        #expect(files.isExecutableFile(atPath: executable.path))
        for suffix in ["apply", "root-helper", "daemon", "containment"] {
            #expect(files.fileExists(atPath: root.appendingPathComponent("uk.brewmdm.\(suffix)").path))
        }
        return status
    }

    private func stagedPostinstall() throws -> String {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Installer/postinstall")
        let body = try String(contentsOf: source, encoding: .utf8)
            .replacingOccurrences(of: "__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__", with: "uk.brewmdm")
            .replacingOccurrences(of: "/Library/", with: "./Library/")
            .replacingOccurrences(of: "/usr/bin/id -u", with: "echo 0")
            // These cases upgrade an install whose account existed.
            .replacingOccurrences(of: "/usr/bin/dscl", with: "true")
            .replacingOccurrences(of: "/usr/bin/stat -f '%u' /dev/console", with: "echo 0")
            .replacingOccurrences(of: "/bin/launchctl", with: "launch_fixture")
        let host = #"""
        launch_fixture() {
            case "$1" in
                print) [ -f "${2#system/}" ] ;;
                bootstrap) name=${3##*/}; : > "${name%.plist}" ;;
                *) return 64 ;;
            esac
        }
        """#
        return host + "\n" + body
    }
}
