import BrewMDMBuild
import BrewMDMXPC
import Darwin
import Foundation
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMHomebrewOwnership
@testable import BrewMDMServiceLifecycle

@Suite("BrewMDM resumable install lifecycle")
struct BrewMDMInstallLifecycleTests {
    @Test("lifecycle console success messages are clear for install and no remaining uninstall state")
    func lifecycleConsoleSuccessMessagesAreClear() {
        #expect(BrewMDMInstallLifecycleConsoleMessage.success(command: .install) == "BrewMDM install completed.")
        #expect(BrewMDMInstallLifecycleConsoleMessage.success(command: .uninstall) == "BrewMDM uninstall completed; no managed install state remains.")
    }

    @Test("lifecycle failures render only a closed command and named stage")
    func lifecycleFailureLogIsClosed() {
        #expect(BrewMDMInstallLifecycleFailureLog.message(
            command: .uninstall,
            stage: .serviceAccountRemoval
        ) == "event=install-lifecycle-failed command=uninstall stage=service-account-removal")
        #expect(BrewMDMInstallLifecycleFailureLog.message(
            command: nil,
            stage: .admission
        ) == "event=install-lifecycle-failed command=unknown stage=admission")
    }

    @Test("uninstall refuses to delete the account without a non-service ownership fallback")
    func restorationRequiresSafeFallbackIdentity() throws {
        let original = BrewMDMInstallState.fixture(
            createdAccount: true,
            ownerID: 702,
            groupID: 703
        ).ownership
        let current = try LifecycleOwnershipSystemFixture().inspectHomebrewOwnership()

        #expect(throws: BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot) {
            try BrewMDMHomebrewOwnershipRestorationPlan.make(
                original: original,
                current: current,
                recordedPrefixVolumeUUID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)),
                currentPrefixVolumeUUID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
            )
        }
    }

    @Test("uninstall accepts a rebooted Homebrew volume with the recorded root inode")
    func restorationAcceptsRootDeviceDriftWithMatchingInode() throws {
        let original = BrewMDMInstallState.fixture(createdAccount: true).ownership
        let current = HomebrewOwnershipSnapshot(entries: original.entries.map { entry in
            HomebrewOwnershipEntry(
                path: entry.path,
                kind: entry.kind,
                owner: "brewmdm",
                group: "brewmdm",
                ownerID: 502,
                groupID: 702,
                stableIdentity: entry.stableIdentity.map {
                    .init(deviceID: $0.deviceID + 1, inode: $0.inode)
                }
            )
        })

        let restoration = try BrewMDMHomebrewOwnershipRestorationPlan.make(
            original: original,
            current: current,
            recordedPrefixVolumeUUID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)),
            currentPrefixVolumeUUID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
        )

        #expect(restoration.entries.allSatisfy {
            $0.ownerID == 501 && $0.groupID == 20
        })
    }

    @Test("a legacy device-and-inode record upgrades once after reboot device drift")
    func legacyRecordUpgradesOnceAfterDeviceDrift() throws {
        let volumeUUID = UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
        let state = LifecycleStateStoreFixture(state: .fixture(
            createdAccount: true,
            prefixVolumeUUID: nil
        ))
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(),
            ownershipSystem: LifecycleOwnershipSystemFixture(
                stableDeviceID: 2,
                boundVolumeUUID: volumeUUID
            ),
            stateStore: state
        )

        try lifecycle.install()
        #expect(try state.read().prefixVolumeUUID == volumeUUID)
        #expect(state.writeCalls == 1)

        try lifecycle.install()
        #expect(state.writeCalls == 1)
    }

    @Test("a recorded inode cannot authorize a different volume UUID")
    func recordedInodeRefusesDifferentVolumeUUID() {
        let state = LifecycleStateStoreFixture(state: .fixture(
            createdAccount: true,
            prefixVolumeUUID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
        ))
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(),
            ownershipSystem: LifecycleOwnershipSystemFixture(
                stableDeviceID: 2,
                boundVolumeUUID: UUID(uuid: (16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1))
            ),
            stateStore: state
        )

        #expect(throws: BrewMDMInstallLifecycleError.recordedPrefixIdentityMismatch) {
            try lifecycle.install()
        }
        #expect(state.writeCalls == 0)
    }

    @Test("a split-point substitution rejects every installer mutation before account creation")
    func splitPointSubstitutionRejectsEveryMutation() {
        let service = LifecycleServiceSystemFixture()
        let ownership = LifecycleOwnershipSystemFixture(boundIdentityStableDeviceID: 2)
        let state = LifecycleStateStoreFixture(state: .fixture(
            createdAccount: true,
            prefixVolumeUUID: nil
        ))
        let shim = ShimFixture()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state,
            commandPathShim: shim
        )

        #expect(throws: BrewMDMInstallLifecycleError.recordedPrefixIdentityMismatch) {
            try lifecycle.install()
        }
        #expect(state.writeCalls == 0)
        #expect(ownership.applyCalls == 0)
        #expect(service.createCalls == 0)
        #expect(service.removalCalls == 0)
        #expect(shim.events.isEmpty)
    }

    @Test("first install rejects a bound-inspection failure before creating an absent account")
    func firstInstallBoundInspectionFailurePrecedesAccountCreation() {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(
            initiallyMigrated: false,
            stableDeviceID: 2,
            boundInspectionFails: true
        )
        let state = LifecycleStateStoreFixture(state: nil)
        let shim = ShimFixture()

        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state,
                commandPathShim: shim
            ).install()
        }
        #expect(service.createCalls == 0)
        #expect(service.removalCalls == 0)
        #expect(ownership.applyCalls == 0)
        #expect(state.writeCalls == 0)
        #expect(shim.events.isEmpty)
    }

    @Test("mutation descriptor rejects a post-attestation substitution without mutation")
    func mutationDescriptorRejectsPostAttestationSubstitution() {
        let service = LifecycleServiceSystemFixture()
        let ownership = LifecycleOwnershipSystemFixture(
            initiallyMigrated: false,
            mutationStableDeviceID: 2
        )
        let state = LifecycleStateStoreFixture(state: .fixture(
            createdAccount: true,
            prefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID
        ))
        let shim = ShimFixture()

        #expect(throws: Error.self) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state,
                commandPathShim: shim
            ).install()
        }
        #expect(service.createCalls == 0)
        #expect(service.removalCalls == 0)
        #expect(ownership.applyCalls == 0)
        #expect(state.writeCalls == 0)
        #expect(shim.events.isEmpty)
    }

    @Test("uninstall plans restoration before mutating the command shim")
    func uninstallRestorationRejectionLeavesShimUntouched() {
        let state = LifecycleStateStoreFixture(state: .fixture(
            createdAccount: true,
            ownerID: 702,
            groupID: 703,
            prefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID
        ))
        let shim = ShimFixture()

        #expect(throws: BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot) {
            try BrewMDMInstallLifecycle(
                serviceSystem: LifecycleServiceSystemFixture(),
                ownershipSystem: LifecycleOwnershipSystemFixture(),
                stateStore: state,
                commandPathShim: shim
            ).uninstall()
        }
        #expect(shim.events.isEmpty)
        #expect(state.writeCalls == 0)
    }

    @Test("reinstall remigrates ownership after account removal interrupted uninstall")
    func reinstallRepairsInterruptedUninstall() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let service = LifecycleServiceSystemFixture(
            removalError: .removeAccount,
            stateAfterRemovalFailure: .teardownInProgress
        )
        let ownership = LifecycleOwnershipSystemFixture()
        let stages = BrewMDMInstallLifecycleStageRecorder()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state,
            stageRecorder: stages
        )

        #expect(throws: LifecycleFixtureError.removeAccount) {
            try lifecycle.uninstall()
        }
        #expect(!ownership.isMigrated)
        #expect(!state.isAbsent)
        #expect(try service.inspectBrewMDMServiceAccount() == .teardownInProgress)
        #expect(stages.stage == .serviceAccountRemoval)

        service.removalError = nil
        try lifecycle.install()

        #expect(ownership.isMigrated)
        #expect(ownership.applyCalls == 1)
        #expect(service.removalCalls == 2)
        #expect(service.createCalls == 1)
    }

    @Test("a second uninstall and later install converge after group removal fails")
    func uninstallAndInstallConvergeAfterGroupRemovalFailure() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let service = LifecycleServiceSystemFixture(
            removalError: .removeAccount,
            stateAfterRemovalFailure: .teardownInProgress
        )
        let ownership = LifecycleOwnershipSystemFixture()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        )

        #expect(throws: LifecycleFixtureError.removeAccount) {
            try lifecycle.uninstall()
        }
        #expect(!state.isAbsent)
        #expect(try service.inspectBrewMDMServiceAccount() == .teardownInProgress)

        service.removalError = nil
        try lifecycle.uninstall()

        #expect(state.isAbsent)
        #expect(try service.inspectBrewMDMServiceAccount() == .absent)

        try lifecycle.install()

        #expect(ownership.isMigrated)
        #expect(service.removalCalls == 2)
        #expect(service.createCalls == 1)
    }

    @Test("the unbound test uninstaller resumes delayed account deletion before retiring its receipt")
    func unboundUninstallerResumesAccountReadback() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let service = LifecycleServiceSystemFixture(stateAfterRemovalFailure: .teardownInProgress)
        service.removalError = BrewMDMServiceAccountLifecycleError.readbackFailed
        let stages = BrewMDMInstallLifecycleStageRecorder()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: LifecycleOwnershipSystemFixture(),
            stateStore: state,
            deviceIdentityKeyRemover: LifecycleDeviceIdentityKeyFixture(isPresent: false),
            stageRecorder: stages
        )
        let diagnostic: String
        do {
            try lifecycle.uninstall()
            Issue.record("expected an interrupted service account teardown")
            return
        } catch {
            try #require(stages.stage == .serviceAccountRemoval)
            try #require(!state.isAbsent)
            diagnostic = BrewMDMInstallLifecycleFailureLog.message(
                command: .uninstall, stage: stages.stage, error: error
            )
        }
        service.removalError = nil
        var observations = 0
        var deletions: [String] = []
        service.removeRecords = {
            try BrewMDMServiceAccountRemoval.perform(
                inspectState: {
                    if deletions.isEmpty { return .exact(userID: 502, groupID: 702, homePresent: false) }
                    // POSIX no longer sees the user. The directory still does,
                    // including on the first retry, before both agree.
                    observations += 1
                    return observations < 3 ? .conflicting : .exactGroupOnly(groupID: 702)
                },
                removeHomeDirectory: { _, _ in Issue.record("home already removed") },
                removeUserRecord: { _, _ in deletions.append("user") },
                removeGroupRecord: { _ in
                    guard observations >= 3 else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
                    deletions.append("group")
                },
                verifyAbsent: {
                    observations += 1
                    guard observations >= 6 else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
                }
            )
        }
        do {
            try lifecycle.uninstall()
        } catch {
            Issue.record("unbound removal stopped at service-account-removal")
            return
        }
        try #require(deletions == ["user", "group"])
        try #require(state.isAbsent)

        // Replay the actual CLI diagnostic at the installed script boundary.
        let harness = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Installer/test-brewmdm-uninstall.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [harness.path, "account-readback", diagnostic]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "unbound removal stopped at service-account-removal")
    }

    @Test("a rerun after the lifecycle finished leaves cleanup for the uninstaller")
    func uninstallRerunsAfterLifecycleFinished() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let service = LifecycleServiceSystemFixture()
        let ownership = LifecycleOwnershipSystemFixture(resolvesNamesAfterRestore: true)
        let key = LifecycleDeviceIdentityKeyFixture(isPresent: true)
        let root = try ShimRootFixture()
        let shim = try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .absent),
            files: root.fileSystem()
        )
        let activation = "private/etc/paths.d/00-brewmdm"
        let runtime = "private/var/db/brewmdm-runtime"
        try root.write(activation, Data("/opt/brewmdm/bin\n".utf8), mode: 0o644)
        try root.makeDirectory(runtime, mode: 0o771)
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state,
            deviceIdentityKeyRemover: key,
            commandPathShim: shim
        )
        var retirements = 0

        try lifecycle.uninstall { retirements += 1 }
        #expect(state.isAbsent)
        try lifecycle.uninstall { retirements += 1 }

        #expect(retirements == 1)
        #expect(service.removalCalls == 1)
        #expect(key.removalCalls == 1)
        #expect(!ownership.isMigrated)
    }

    @Test("a rerun without install state leaves residual shim state untouched", arguments: [
        "private/etc/paths.d/00-brewmdm",
        "private/var/db/brewmdm-runtime",
    ])
    func uninstallWithoutStateRefusesResidualShim(path: String) throws {
        let root = try ShimRootFixture()
        let sentinel = root.root.appendingPathComponent(path)
        // A dangling symlink is not absence; neither readback should follow it.
        let target = "fixture-missing-target"
        try FileManager.default.createSymbolicLink(atPath: sentinel.path, withDestinationPath: target)
        let shim = try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .absent),
            files: root.fileSystem()
        )
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(initialState: .absent),
            ownershipSystem: LifecycleOwnershipSystemFixture(initiallyMigrated: false),
            stateStore: LifecycleStateStoreFixture(state: nil),
            commandPathShim: shim
        )

        #expect(throws: BrewMDMInstallStateError.absent) { try lifecycle.uninstall() }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: sentinel.path) == target)
    }

    @Test("reinstall does not remove a partial account it did not create")
    func reinstallRejectsUnownedPartialAccount() {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: false))
        let service = LifecycleServiceSystemFixture(initialState: .teardownInProgress)
        let ownership = LifecycleOwnershipSystemFixture()

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state
            ).install()
        }

        #expect(service.removalCalls == 0)
        #expect(service.createCalls == 0)
        #expect(ownership.applyCalls == 0)
    }

    @Test("a first install whose created account never reads back exact rolls that account back")
    func firstInstallRollsBackAnAccountItCannotConfirm() throws {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        service.stateAfterCreation = .absent
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false)
        let state = LifecycleStateStoreFixture(state: nil)

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state
            ).install()
        }

        #expect(service.createCalls == 1)
        #expect(service.rollbackCalls == 1)
        #expect(try service.inspectBrewMDMServiceAccount() == .absent)
        #expect(state.writeCalls == 0)
        #expect(ownership.applyCalls == 0)
    }

    @Test("a recorded install that recreates an account it cannot confirm leaves nothing half-made")
    func recordedInstallRollsBackAnAccountItCannotConfirm() throws {
        // A record without the volume UUID is upgraded once on the first
        // reconcile, so record it to compare the state byte for byte.
        let original = BrewMDMInstallState.fixture(
            createdAccount: true,
            prefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID
        )
        let state = LifecycleStateStoreFixture(state: original)
        let service = LifecycleServiceSystemFixture(initialState: .teardownInProgress)
        service.stateAfterCreation = .teardownInProgress
        let ownership = LifecycleOwnershipSystemFixture()

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state
            ).install()
        }

        #expect(service.removalCalls == 1)
        #expect(service.createCalls == 1)
        #expect(service.rollbackCalls == 1)
        #expect(try state.read() == original)
        #expect(ownership.applyCalls == 0)
    }

    @Test("uninstall restores entries created after the installation snapshot")
    func uninstallRestoresPostMigrationEntries() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let service = LifecycleServiceSystemFixture()
        let ownership = LifecycleOwnershipSystemFixture(includesPostMigrationEntry: true)

        try BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        ).uninstall()

        #expect(ownership.restoredSnapshot?.entries.map(\.path).contains(
            "/opt/homebrew/Cellar/new-formula/1.0/bin/new-formula"
        ) == true)
        let postMigrationEntry = ownership.restoredSnapshot?.entries.first {
            $0.path == "/opt/homebrew/Cellar/new-formula/1.0/bin/new-formula"
        }
        #expect(postMigrationEntry?.ownerID == 501)
        #expect(postMigrationEntry?.groupID == 20)
        #expect(service.removalCalls == 1)
        #expect(state.isAbsent)
    }

    @Test("every path of a shared inode restores to the owner the inode had at install")
    func restorationGivesSharedInodeOneOwner() throws {
        let fixture = BrewMDMInstallState.fixture(createdAccount: true).ownership
        let recordedLink = "/opt/homebrew/Cellar/zsh/5.9/bin/zsh"
        let laterLink = "/opt/homebrew/Cellar/zsh/5.9/bin/zsh-5.9"
        let original = HomebrewOwnershipSnapshot(entries: fixture.entries + [
            .init(
                path: recordedLink,
                kind: .regularFile,
                owner: "",
                group: "",
                ownerID: 801,
                groupID: 802,
                stableIdentity: .init(deviceID: 1, inode: 10)
            ),
        ])
        let current = HomebrewOwnershipSnapshot(entries: (original.entries.map(\.path) + [laterLink]).map { path in
            HomebrewOwnershipEntry(
                path: path,
                kind: path == "/opt/homebrew" ? .directory : .regularFile,
                owner: "brewmdm",
                group: "brewmdm",
                ownerID: 702,
                groupID: 703,
                stableIdentity: path == laterLink
                    ? HomebrewOwnershipStableIdentity(deviceID: 1, inode: 10)
                    : original.entries.first { $0.path == path }?.stableIdentity
            )
        })

        let restoration = try BrewMDMHomebrewOwnershipRestorationPlan.make(
            original: original,
            current: current,
            recordedPrefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID,
            currentPrefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID
        )

        let shared = restoration.entries.filter { $0.stableIdentity?.inode == 10 }
        #expect(shared.map(\.path) == [recordedLink, laterLink])
        #expect(shared.allSatisfy { $0.ownerID == 801 && $0.groupID == 802 })
        #expect(restoration.entries.first { $0.path == "/opt/homebrew" }?.ownerID == 501)
    }

    @Test("uninstall accepts live owner names omitted by persisted install state")
    func uninstallAcceptsResolvedOwnershipNames() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let service = LifecycleServiceSystemFixture()
        let ownership = LifecycleOwnershipSystemFixture(resolvesNamesAfterRestore: true)

        try BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        ).uninstall()

        #expect(service.removalCalls == 1)
        #expect(state.isAbsent)
    }

    @Test("uninstall removes the System-keychain device identity and accepts its absence")
    func uninstallRemovesDeviceIdentityKeyIdempotently() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let service = LifecycleServiceSystemFixture()
        let ownership = LifecycleOwnershipSystemFixture()
        let key = LifecycleDeviceIdentityKeyFixture(isPresent: true)
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state,
            deviceIdentityKeyRemover: key
        )

        try lifecycle.uninstall()
        #expect(!key.isPresent)
        #expect(key.removalCalls == 1)

        try key.removeDeviceIdentityKeyIfPresent()
        #expect(!key.isPresent)
        #expect(key.removalCalls == 2)
    }

    @Test("uninstall removes endpoint-log status before removing a created service account")
    func uninstallRemovesEndpointLogStatusArtifacts() throws {
        let events = LifecycleUninstallEvents()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(events: events),
            ownershipSystem: LifecycleOwnershipSystemFixture(),
            stateStore: LifecycleStateStoreFixture(state: .fixture(createdAccount: true)),
            endpointLogStatusArtifactRemover: LifecycleEndpointLogStatusArtifactRemover(events: events)
        )

        try lifecycle.uninstall()

        let values = events.values
        let removal = try #require(values.firstIndex(of: "endpoint-log-status-removal"))
        let account = try #require(values.firstIndex(of: "service-account-removal"))
        #expect(removal < account)
    }

    @Test("System-keychain removal uses the application tag and treats absent as success")
    func systemKeychainDeviceIdentityRemovalIsIdempotent() throws {
        var keyIsPresent = true
        var openedPath: String?
        var deletedApplicationTag: Data?

        let remove = {
            try BrewMDMSystemKeychainDeviceIdentityKeyRemoval.remove(
                openKeychain: { path in
                    openedPath = path
                    return "opened-system-keychain"
                },
                delete: { _, applicationTag in
                    deletedApplicationTag = applicationTag
                    defer { keyIsPresent = false }
                    return keyIsPresent ? errSecSuccess : errSecItemNotFound
                }
            )
        }

        try remove()
        #expect(!keyIsPresent)
        #expect(openedPath == "/Library/Keychains/System.keychain")
        #expect(
            deletedApplicationTag
                == Data(BrewMDMSystemKeychainDeviceIdentityKeyRemovalQuery.applicationTag.utf8)
        )

        try remove()
        #expect(!keyIsPresent)
    }

    @Test("restoration read-back rejects a numeric ownership substitution")
    func restorationReadbackRequiresNumericOwnership() {
        let expected = BrewMDMInstallState.fixture(createdAccount: true).ownership
        let observed = HomebrewOwnershipSnapshot(entries: expected.entries.map { entry in
            HomebrewOwnershipEntry(
                path: entry.path,
                kind: entry.kind,
                owner: "installer",
                group: "staff",
                ownerID: (entry.ownerID ?? 0) + 1,
                groupID: entry.groupID,
                stableIdentity: entry.stableIdentity
            )
        })

        #expect(!BrewMDMHomebrewOwnershipRestorationPlan.matchesExactReadback(
            expected: expected,
            observed: observed
        ))
    }

    @Test("uninstall retains state and account when the restored tree changes before removal")
    func uninstallRequiresWholeTreeRestorationReadback() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let service = LifecycleServiceSystemFixture()
        let ownership = LifecycleOwnershipSystemFixture(addsEntryAfterRestore: true)
        let stages = BrewMDMInstallLifecycleStageRecorder()

        #expect(throws: HomebrewOwnershipMigrationError.readbackFailed) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state,
                stageRecorder: stages
            ).uninstall()
        }

        #expect(service.removalCalls == 0)
        #expect(!state.isAbsent)
        #expect(stages.stage == .homebrewOwnershipRestorationReadback)
    }

    @Test("reinstall records a recreated account before remigrating")
    func reinstallRecordsRecreatedAccount() throws {
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: false))
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture()

        try BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        ).install()

        #expect(try state.read().createdAccount)
        #expect(try state.read().prefixVolumeUUID != nil)
        #expect(service.createCalls == 1)
        #expect(ownership.applyCalls == 0)
    }

    @Test("shim marker bytes are canonical and closed")
    func shimMarkerBytesAreCanonical() {
        #expect(BrewCommandPathShimStatus.available.markerBytes == Data("{\"version\":1,\"status\":\"available\"}\n".utf8))
        #expect(BrewCommandPathShimStatus.externalManagerPresent.markerBytes == Data("{\"version\":1,\"status\":\"external-manager-present\"}\n".utf8))
        #expect(BrewCommandPathShimStatus.collisionCheckUnavailable.markerBytes == Data("{\"version\":1,\"status\":\"collision-check-unavailable\"}\n".utf8))
    }

    @Test("shim uninstall precedes ownership teardown and leaves tombstone")
    func shimUninstallIsFirstAndResumable() throws {
        let events = ShimFixture()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(),
            ownershipSystem: LifecycleOwnershipSystemFixture(),
            stateStore: LifecycleStateStoreFixture(state: .fixture(createdAccount: true)),
            commandPathShim: events
        )
        try lifecycle.uninstall()
        #expect(events.events == ["tombstone"])
    }

    @Test("both first install and upgrade reconcile legacy runtime state")
    func installAndUpgradeBothReconcileRuntimeState() throws {
        let firstInstallShim = ShimFixture()
        try BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(initialState: .absent),
            ownershipSystem: LifecycleOwnershipSystemFixture(initiallyMigrated: false),
            stateStore: LifecycleStateStoreFixture(state: nil),
            commandPathShim: firstInstallShim
        ).install()
        #expect(firstInstallShim.events == ["reconcile"])

        let upgradeShim = ShimFixture()
        try BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(),
            ownershipSystem: LifecycleOwnershipSystemFixture(),
            stateStore: LifecycleStateStoreFixture(state: .fixture(createdAccount: true)),
            commandPathShim: upgradeShim
        ).install()
        #expect(upgradeShim.events == ["reconcile"])
    }

    @Test("production first-install composition defers shim identity lookup until account creation")
    func firstInstallDefersCommandPathShimFactory() throws {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let factory = ShimFactoryFixture()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: LifecycleOwnershipSystemFixture(initiallyMigrated: false),
            stateStore: LifecycleStateStoreFixture(state: nil),
            commandPathShimFactory: {
                factory.callCount += 1
                factory.serviceStates.append(try service.inspectBrewMDMServiceAccount())
                return ShimFixture()
            }
        )

        #expect(factory.callCount == 0)
        try lifecycle.install()
        #expect(service.createCalls == 1)
        #expect(factory.callCount == 1)
        #expect(factory.serviceStates == [.exact])
    }

    @Test("shim activation is last, while collision and probe failure stay inactive")
    func shimReconciliationActivatesOnlyAfterRuntimeReadback() throws {
        let availableFiles = ShimFileSystemFixture()
        #expect(try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .absent),
            files: availableFiles
        ).reconcile() == .available)
        #expect(availableFiles.events == [
            "legacy-runtime-removal",
            "validate",
            "launcher",
            "marker:available",
            "runtime-directory",
            "activate",
        ])

        let collisionFiles = ShimFileSystemFixture()
        #expect(try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .externalManagerPresent),
            files: collisionFiles
        ).reconcile() == .externalManagerPresent)
        #expect(collisionFiles.events == [
            "legacy-runtime-removal",
            "deactivate",
            "marker:external-manager-present",
            "runtime-directory",
        ])

        let unavailableFiles = ShimFileSystemFixture()
        #expect(try BrewCommandPathShimLifecycle(
            probe: ThrowingShimProbeFixture(),
            files: unavailableFiles
        ).reconcile() == .collisionCheckUnavailable)
        #expect(unavailableFiles.events == [
            "legacy-runtime-removal",
            "deactivate",
            "marker:collision-check-unavailable",
            "runtime-directory",
        ])
    }

    @Test("an unavailable shim reports the failed dependency without activating")
    func shimRefusalNamesFailedDependency() throws {
        for observerVerified in [false, true] {
            let failures = FailureMessageFixture()
            let files = ShimFileSystemFixture()
            let probe = DarwinBrewCommandPathShimProbe(
                signingInfo: ShimSigningInfoFixture(),
                observerURL: URL(fileURLWithPath: "/fixture/observer"),
                verifyObserver: { _, _ in observerVerified },
                versionOutput: { throw BrewCommandPathShimProbeError.serviceAccountUnavailable },
                detectsExternalManager: { _ in false }
            )
            try BrewMDMInstallLifecycle(
                serviceSystem: LifecycleServiceSystemFixture(initialState: .absent),
                ownershipSystem: LifecycleOwnershipSystemFixture(initiallyMigrated: false),
                stateStore: LifecycleStateStoreFixture(state: nil),
                commandPathShim: BrewCommandPathShimLifecycle(probe: probe, files: files),
                commandPathShimFailureRecorder: { failures.record($0) }
            ).install()

            let cause = observerVerified ? "service-account-unavailable" : "observer-verification-failed"
            #expect(failures.messages == ["event=command-path-shim-reconciliation-failed cause=\(cause)"])
            #expect(files.events.contains("marker:collision-check-unavailable"))
            #expect(!files.events.contains("activate"))
        }
    }

    @Test("shim filesystem construction names a missing service user or group", arguments: [true, false])
    func shimFactoryRefusalNamesMissingServiceIdentity(missingUser: Bool) throws {
        let fixture = try ShimRootFixture()
        let root = fixture.root
        let state = LifecycleStateStoreFixture(state: nil)
        let failures = FailureMessageFixture()
        try BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(initialState: .absent),
            ownershipSystem: LifecycleOwnershipSystemFixture(initiallyMigrated: false),
            stateStore: state,
            commandPathShimFactory: {
                BrewCommandPathShimLifecycle(
                    probe: ThrowingShimProbeFixture(),
                    files: try DarwinBrewCommandPathShimFileSystem(
                        root: root,
                        expectedUserID: getuid(),
                        expectedGroupID: getgid(),
                        runtimeIdentityLookup: .init(
                            userID: { missingUser ? nil : getuid() },
                            groupID: { missingUser ? getgid() : nil }
                        ),
                        legacyRuntimeParentGroupID: getgid()
                    )
                )
            },
            commandPathShimFailureRecorder: { failures.record($0) }
        ).install()

        #expect(failures.messages == ["event=command-path-shim-reconciliation-failed cause=service-account-unavailable"])
        #expect(try state.read().createdAccount)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("private/etc/paths.d/00-brewmdm").path))
    }

    @Test("shim probe verifies the packaged observer before applying the existing collision detector")
    func shimProbeRequiresVerifiedObserverAndUsesExistingDetector() throws {
        let signing = ShimSigningInfoFixture()
        let unavailable = DarwinBrewCommandPathShimProbe(
            signingInfo: signing,
            observerURL: URL(fileURLWithPath: "/fixed/observer"),
            verifyObserver: { _, _ in false },
            versionOutput: { throw LifecycleFixtureError.shim },
            detectsExternalManager: { _ in false }
        )
        #expect(try unavailable.collision() == .unavailable(.observerVerificationFailed))

        let absent = DarwinBrewCommandPathShimProbe(
            signingInfo: signing,
            observerURL: URL(fileURLWithPath: "/fixed/observer"),
            verifyObserver: { _, identity in
                identity.teamIdentifier == "TEAMID"
                    && identity.bundleIdentifier
                        == "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).command-observer"
            },
            versionOutput: { Data([0x01]) },
            detectsExternalManager: { _ in false }
        )
        #expect(try absent.collision() == .absent)

        let externalManager = DarwinBrewCommandPathShimProbe(
            signingInfo: signing,
            observerURL: URL(fileURLWithPath: "/fixed/observer"),
            verifyObserver: { _, _ in true },
            versionOutput: { Data([0x01]) },
            detectsExternalManager: { _ in true }
        )
        #expect(try externalManager.collision() == .externalManagerPresent)
    }

    @Test("native version probe has one allowlisted variable and an empty disposable HOME")
    func nativeVersionProbeUsesIsolatedAuthority() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let authority = fixture.authority()
        var homePath = ""

        try authority.withInitiallyEmptyHome { home in
            homePath = home
            let process = try DarwinBrewCommandPathShimProbe.fixedNativeVersionProcess(
                home: home,
                serviceAccountExists: { true }
            )
            #expect(process.environment == [:])
            #expect(process.arguments?.contains("HOME=\(home)") == true)
            #expect(process.currentDirectoryURL?.path == "/")
            #expect(home == fixture.parent
                .appendingPathComponent(DarwinBrewCommandPathShimProbeHome.leafName).path)
            #expect(!["/var/root", "/private/var/root", "/var/db/brewmdm",
                      "/private/var/db/brewmdm"].contains(home))
            let contents = try FileManager.default.contentsOfDirectory(atPath: home)
            let homeURL = URL(fileURLWithPath: home)
            let mode = try fixture.mode(at: homeURL)
            let owner = try fixture.owner(at: homeURL)
            let group = try fixture.group(at: homeURL)
            #expect(contents.isEmpty)
            #expect(mode == 0o700)
            #expect(owner == geteuid())
            #expect(group == getegid())
        }

        #expect(!homePath.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: homePath))
        #expect(try fixture.mode(at: fixture.parent) == 0o755)
        #expect(try fixture.owner(at: fixture.parent) == geteuid())
        #expect(try fixture.group(at: fixture.parent) == getegid())
    }

    @Test("native version probe never executes the Homebrew prefix as root")
    func nativeVersionProbeNeverRunsPrefixAsRoot() throws {
        let process = try DarwinBrewCommandPathShimProbe.fixedNativeVersionProcess(
            home: "/probe-home",
            serviceAccountExists: { true }
        )
        let arguments = try #require(process.arguments)
        #expect(process.executableURL?.path == "/usr/bin/sudo")
        #expect(process.executableURL?.path != BrewCommandPathShimAssets.nativeBrewPath)
        #expect(arguments == [
            "-n", "-u", "brewmdm", "-g", "brewmdm", "--",
            "/usr/bin/env", "-i", "HOME=/probe-home",
            BrewCommandPathShimAssets.nativeBrewPath, "--version",
        ])
        let user = try #require(arguments.firstIndex(of: "-u"))
        let brew = try #require(arguments.firstIndex(of: BrewCommandPathShimAssets.nativeBrewPath))
        #expect(user < brew)
        #expect(!arguments.contains("-E"))
        #expect(!arguments.contains { $0.hasPrefix("--preserve-env") })
        // sudo resets HOME to the target user's home, so nothing is passed
        // through its environment: the isolation is applied after the drop.
        #expect(process.environment == [:])
    }

    @Test("native version child receives only the disposable HOME after the privilege drop")
    func nativeVersionChildReceivesOnlyTheDisposableHome() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let stub = fixture.parent.appendingPathComponent("stub-brew")
        try Data("#!/bin/sh\nprintf 'HOME=%s\\nLEAK=%s\\n' \"$HOME\" \"${BREW_CONFIG-unset}\"\n".utf8).write(to: stub)
        guard chmod(stub.path, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        // Stands in for the environment sudo hands the command after it has
        // reset HOME to the service account's home and kept other variables.
        let process = Process()
        let arguments = DarwinBrewCommandPathShimProbe.nativeVersionChildArguments(
            home: "/disposable home",
            nativeBrewPath: stub.path
        )
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        process.environment = ["HOME": "/var/db/brewmdm", "BREW_CONFIG": "leak", "PATH": "/usr/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        #expect(String(bytes: data, encoding: .utf8) == "HOME=/disposable home\nLEAK=unset\n")
    }

    @Test("probe home provisioning is unavailable, and creates nothing, when the leaf account cannot be resolved")
    func probeHomeWithoutLeafAccountCreatesNothing() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let authority = DarwinBrewCommandPathShimProbeHome(
            parent: fixture.parent,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            leafIdentity: { throw BrewCommandPathShimProbeError.serviceAccountUnavailable }
        )
        var executed = false
        #expect(throws: BrewCommandPathShimProbeError.serviceAccountUnavailable) {
            try authority.withInitiallyEmptyHome { _ in executed = true }
        }
        #expect(!executed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.parent.path).isEmpty)
    }

    @Test("native version probe is unavailable and runs nothing without the service account")
    func nativeVersionProbeUnavailableWithoutServiceAccount() throws {
        #expect(throws: BrewCommandPathShimProbeError.serviceAccountUnavailable) {
            try DarwinBrewCommandPathShimProbe.fixedNativeVersionProcess(
                home: "/probe-home",
                serviceAccountExists: { false }
            )
        }

        let fixture = try ShimProbeHomeParentFixture()
        let authority = fixture.authority()
        let signing = ShimSigningInfoFixture()
        let probe = DarwinBrewCommandPathShimProbe(
            signingInfo: signing,
            observerURL: URL(fileURLWithPath: "/fixed/observer"),
            verifyObserver: { _, _ in true },
            versionOutput: {
                try DarwinBrewCommandPathShimProbe.fixedNativeVersionOutput(
                    home: authority,
                    serviceAccountExists: { false }
                )
            },
            detectsExternalManager: { _ in false }
        )
        let files = ShimFileSystemFixture()
        #expect(try BrewCommandPathShimLifecycle(probe: probe, files: files).reconcile()
            == .collisionCheckUnavailable)
        #expect(!files.events.contains("activate"))
        withExtendedLifetime(fixture) {}
    }

    @Test("probe HOME refuses pathname substitution by descriptor identity")
    func probeHomeRefusesSubstitution() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let original = fixture.parent.appendingPathComponent(
            DarwinBrewCommandPathShimProbeHome.leafName,
            isDirectory: true
        )
        let held = fixture.parent.appendingPathComponent("held", isDirectory: true)
        let replacement = fixture.parent.appendingPathComponent("replacement", isDirectory: true)
        try fixture.makeDirectory(replacement, mode: 0o700)
        let authority = fixture.authority(beforeIdentityReadback: {
            guard rename(original.path, held.path) == 0,
                  rename(replacement.path, original.path) == 0
            else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        })

        #expect(throws: BrewCommandPathShimProbeHomeError(.verifyInitialLink, .metadataMismatch)) {
            try authority.withInitiallyEmptyHome { _ in }
        }
        #expect(FileManager.default.fileExists(atPath: original.path))
        #expect(FileManager.default.fileExists(atPath: held.path))
    }

    @Test("probe HOME residue is retained, rejected, and never silently reused")
    func probeHomeResidueFailsClosed() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let authority = fixture.authority()
        let residue = fixture.parent
            .appendingPathComponent(DarwinBrewCommandPathShimProbeHome.leafName)
            .appendingPathComponent("unexpected")

        #expect(throws: BrewCommandPathShimProbeHomeError(.inspectFinalContents, .unexpectedEntry)) {
            try authority.withInitiallyEmptyHome { home in
                #expect(FileManager.default.createFile(
                    atPath: URL(fileURLWithPath: home).appendingPathComponent("unexpected").path,
                    contents: Data("residue".utf8)
                ))
            }
        }
        #expect(FileManager.default.fileExists(atPath: residue.path))
        #expect(throws: BrewCommandPathShimProbeHomeError(.createLeaf, .alreadyExists)) {
            try authority.withInitiallyEmptyHome { _ in }
        }
    }

    @Test(
        "a probe HOME an earlier probe left, empty or holding all or part of Homebrew's empty cache chain, is replaced",
        arguments: [0, 1, 2, 3]
    )
    func probeHomeClearsLeftover(cacheChainDepth: Int) throws {
        let fixture = try ShimProbeHomeParentFixture()
        let leftover = fixture.parent.appendingPathComponent(
            DarwinBrewCommandPathShimProbeHome.leafName,
            isDirectory: true
        )
        try fixture.makeDirectory(leftover, mode: 0o700)
        try ShimProbeHomeParentFixture.makeHomebrewCacheChain(in: leftover, depth: cacheChainDepth)
        let leftoverInode = try fixture.inode(at: leftover)
        var executed = false

        try fixture.authority().withInitiallyEmptyHome { home in
            executed = true
            let homeURL = URL(fileURLWithPath: home)
            let contents = try FileManager.default.contentsOfDirectory(atPath: home)
            let inode = try fixture.inode(at: homeURL)
            let mode = try fixture.mode(at: homeURL)
            #expect(contents.isEmpty)
            #expect(inode != leftoverInode)
            #expect(mode == 0o700)
        }

        #expect(executed)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }

    @Test("the empty Homebrew cache chain the native child creates is removed after the probe")
    func probeHomeRemovesChildCacheChain() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let output = try fixture.authority().withInitiallyEmptyHome { home in
            try ShimProbeHomeParentFixture.makeHomebrewCacheChain(in: URL(fileURLWithPath: home))
            return "version"
        }

        #expect(output == "version")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.parent.path).isEmpty)
    }

    @Test("a probe HOME an earlier probe left holding Homebrew's cache files and directories is cleared and replaced")
    func probeHomeClearsStaleHomebrewCacheContent() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let leftover = fixture.parent.appendingPathComponent(
            DarwinBrewCommandPathShimProbeHome.leafName,
            isDirectory: true
        )
        try fixture.makeDirectory(leftover, mode: 0o700)
        try ShimProbeHomeParentFixture.makeStaleHomebrewCacheContent(in: leftover)
        var executed = false

        try fixture.authority().withInitiallyEmptyHome { home in
            executed = true
            let contents = try FileManager.default.contentsOfDirectory(atPath: home)
            #expect(contents.isEmpty)
        }

        #expect(executed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.parent.path).isEmpty)
    }

    @Test("a cache left by the installer account is removed before switching to the probe account")
    func probeHomeClearsInstallerCache() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let leftover = fixture.parent.appendingPathComponent(DarwinBrewCommandPathShimProbeHome.leafName)
        try fixture.makeDirectory(leftover, mode: 0o700)
        try ShimProbeHomeParentFixture.makeStaleHomebrewCacheContent(in: leftover)
        let probeOwner: uid_t = geteuid() == 0 ? 65534 : 0
        let authority = DarwinBrewCommandPathShimProbeHome(
            parent: fixture.parent, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
            leafIdentity: { (probeOwner, getegid()) }
        )
        do {
            let owner = try authority.withInitiallyEmptyHome { home in
                #expect(try FileManager.default.contentsOfDirectory(atPath: home).isEmpty)
                return try fixture.owner(at: URL(fileURLWithPath: home))
            }
            #expect(owner == probeOwner)
        } catch let error as BrewCommandPathShimProbeHomeError where geteuid() != 0 {
            // An unprivileged runner cannot assign the new directory to another uid.
            // It must have removed the entire old tree and created a fresh leaf first.
            #expect(error == BrewCommandPathShimProbeHomeError(.setLeafOwner, .permissionDenied))
            #expect(try FileManager.default.contentsOfDirectory(atPath: leftover.path).isEmpty)
            try fixture.authority().withInitiallyEmptyHome { _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.parent.path).isEmpty)
    }

    @Test("the cache cleanup budget applies across sibling directories")
    func probeHomeBoundsCacheEntries() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let leftover = fixture.parent.appendingPathComponent(DarwinBrewCommandPathShimProbeHome.leafName)
        try fixture.makeDirectory(leftover, mode: 0o700)
        try ShimProbeHomeParentFixture.makeHomebrewCacheChain(in: leftover)
        let cache = leftover.appendingPathComponent("Library/Caches/Homebrew")
        for branch in ["first", "second"] {
            let child = cache.appendingPathComponent(branch)
            try fixture.makeDirectory(child, mode: 0o755)
            for index in 0..<128 {
                try Data().write(to: child.appendingPathComponent(String(index)))
            }
        }
        #expect(throws: BrewCommandPathShimProbeHomeError(.createLeaf, .alreadyExists)) {
            try fixture.authority().withInitiallyEmptyHome { _ in Issue.record("Oversized cache admitted") }
        }
        #expect(FileManager.default.fileExists(atPath: cache.path))
    }

    @Test("Homebrew's cache content the native child leaves is removed after the probe")
    func probeHomeRemovesChildCacheContent() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let output = try fixture.authority().withInitiallyEmptyHome { home in
            try ShimProbeHomeParentFixture.makeStaleHomebrewCacheContent(in: URL(fileURLWithPath: home))
            return "version"
        }

        #expect(output == "version")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.parent.path).isEmpty)
    }

    @Test("a link inside Homebrew's cache is removed itself and never followed")
    func probeHomeUnlinksCacheLinkWithoutFollowing() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let outside = fixture.parent.appendingPathComponent("outside", isDirectory: true)
        try fixture.makeDirectory(outside, mode: 0o755)
        let kept = outside.appendingPathComponent("kept")
        #expect(FileManager.default.createFile(atPath: kept.path, contents: Data("x".utf8)))

        try fixture.authority().withInitiallyEmptyHome { home in
            let cache = URL(fileURLWithPath: home).appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            guard symlink(outside.path, cache.appendingPathComponent("link").path) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        }

        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.parent.path) == ["outside"])
    }

    @Test("a linked Library in a leftover probe HOME is neither followed nor cleared")
    func probeHomeRefusesLeftoverLinkedLibrary() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let outside = fixture.parent.appendingPathComponent("outside", isDirectory: true)
        try fixture.makeDirectory(outside, mode: 0o755)
        try ShimProbeHomeParentFixture.makeStaleHomebrewCacheContent(in: outside, library: false)
        let leftover = fixture.parent.appendingPathComponent(
            DarwinBrewCommandPathShimProbeHome.leafName,
            isDirectory: true
        )
        try fixture.makeDirectory(leftover, mode: 0o700)
        guard symlink(outside.path, leftover.appendingPathComponent("Library").path) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        var executed = false

        #expect(throws: BrewCommandPathShimProbeHomeError(.createLeaf, .alreadyExists)) {
            try fixture.authority().withInitiallyEmptyHome { _ in executed = true }
        }

        #expect(!executed)
        #expect(FileManager.default.fileExists(
            atPath: outside.appendingPathComponent("Caches/Homebrew/tool-selection/git").path
        ))
    }

    @Test("anything beside Homebrew's cache directory is retained and refused")
    func probeHomeKeepsCacheChainContents() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let authority = fixture.authority()
        let leaf = fixture.parent.appendingPathComponent(DarwinBrewCommandPathShimProbeHome.leafName)
        let cached = leaf.appendingPathComponent("Library/Caches/cached")

        #expect(throws: BrewCommandPathShimProbeHomeError(.inspectFinalContents, .unexpectedEntry)) {
            try authority.withInitiallyEmptyHome { home in
                try ShimProbeHomeParentFixture.makeHomebrewCacheChain(in: URL(fileURLWithPath: home))
                #expect(FileManager.default.createFile(atPath: cached.path, contents: Data("x".utf8)))
            }
        }
        #expect(FileManager.default.fileExists(atPath: cached.path))
        #expect(throws: BrewCommandPathShimProbeHomeError(.createLeaf, .alreadyExists)) {
            try authority.withInitiallyEmptyHome { _ in }
        }
        #expect(FileManager.default.fileExists(atPath: cached.path))
    }

    @Test("a linked Library in the probe HOME is never followed when the cache chain is removed")
    func probeHomeNeverFollowsLinkedLibrary() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let outside = fixture.parent.appendingPathComponent("outside", isDirectory: true)
        try fixture.makeDirectory(outside, mode: 0o755)
        try FileManager.default.createDirectory(
            at: outside.appendingPathComponent("Caches/Homebrew", isDirectory: true),
            withIntermediateDirectories: true
        )

        #expect(throws: BrewCommandPathShimProbeHomeError(.inspectFinalContents, .unexpectedEntry)) {
            try fixture.authority().withInitiallyEmptyHome { home in
                let library = URL(fileURLWithPath: home).appendingPathComponent("Library")
                guard symlink(outside.path, library.path) == 0 else {
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
            }
        }
        #expect(FileManager.default.fileExists(
            atPath: outside.appendingPathComponent("Caches/Homebrew").path
        ))
    }

    @Test("a link at the probe HOME name is neither followed nor removed")
    func probeHomeRefusesLinkedLeftover() throws {
        let fixture = try ShimProbeHomeParentFixture()
        let target = fixture.parent.appendingPathComponent("target", isDirectory: true)
        try fixture.makeDirectory(target, mode: 0o700)
        let link = fixture.parent.appendingPathComponent(DarwinBrewCommandPathShimProbeHome.leafName)
        guard symlink(target.path, link.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var executed = false

        #expect(throws: BrewCommandPathShimProbeHomeError(.createLeaf, .alreadyExists)) {
            try fixture.authority().withInitiallyEmptyHome { _ in executed = true }
        }
        #expect(!executed)
        var linked = stat()
        #expect(lstat(link.path, &linked) == 0)
        #expect((linked.st_mode & S_IFMT) == S_IFLNK)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    @Test("unsafe probe HOME parent prevents execution")
    func probeHomeRejectsWritableParent() throws {
        let fixture = try ShimProbeHomeParentFixture(mode: 0o775)
        var executed = false

        #expect(throws: BrewCommandPathShimProbeHomeError(.verifyParent, .metadataMismatch)) {
            try fixture.authority().withInitiallyEmptyHome { _ in executed = true }
        }
        #expect(!executed)
    }

    @Test("a recorded install reports the failed probe HOME operation without activating")
    func recordedInstallReportsProbeHomeRefusal() throws {
        let home = try ShimProbeHomeParentFixture(mode: 0o775)
        let authority = home.authority()
        let failures = FailureMessageFixture()
        let files = ShimFileSystemFixture()
        let probe = DarwinBrewCommandPathShimProbe(
            signingInfo: ShimSigningInfoFixture(),
            observerURL: URL(fileURLWithPath: "/fixture/observer"),
            verifyObserver: { _, _ in true },
            versionOutput: {
                try DarwinBrewCommandPathShimProbe.fixedNativeVersionOutput(
                    home: authority,
                    serviceAccountExists: {
                        Issue.record("probe HOME refusal must precede child preparation")
                        return false
                    }
                )
            },
            detectsExternalManager: { _ in false }
        )
        let state = LifecycleStateStoreFixture(state: .fixture(
            createdAccount: true,
            prefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID
        ))
        try BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(),
            ownershipSystem: LifecycleOwnershipSystemFixture(),
            stateStore: state,
            commandPathShim: BrewCommandPathShimLifecycle(probe: probe, files: files),
            commandPathShimFailureRecorder: { failures.record($0) }
        ).install()

        #expect(failures.messages == [
            "event=command-path-shim-reconciliation-failed cause=probe-home-unavailable"
                + " operation=verify-parent reason=metadata-mismatch",
        ])
        #expect(files.events.contains("marker:collision-check-unavailable"))
        #expect(!files.events.contains("activate"))
        #expect(state.writeCalls == 0)
    }

    @Test("a recorded install activates the shim over the cache-chain probe HOME an earlier probe left")
    func recordedInstallActivatesOverLeftoverProbeHome() throws {
        let home = try ShimProbeHomeParentFixture()
        let leftover = home.parent.appendingPathComponent(
            DarwinBrewCommandPathShimProbeHome.leafName,
            isDirectory: true
        )
        try home.makeDirectory(leftover, mode: 0o700)
        try ShimProbeHomeParentFixture.makeHomebrewCacheChain(in: leftover)
        let authority = home.authority()
        let failures = FailureMessageFixture()
        let files = ShimFileSystemFixture()
        let probe = DarwinBrewCommandPathShimProbe(
            signingInfo: ShimSigningInfoFixture(),
            observerURL: URL(fileURLWithPath: "/fixture/observer"),
            verifyObserver: { _, _ in true },
            versionOutput: {
                try authority.withInitiallyEmptyHome { child in
                    // The native child creates Homebrew's default cache chain.
                    try ShimProbeHomeParentFixture.makeHomebrewCacheChain(in: URL(fileURLWithPath: child))
                    return Data("Homebrew 7.0.0\n".utf8)
                }
            },
            detectsExternalManager: { _ in false }
        )
        let state = LifecycleStateStoreFixture(state: .fixture(
            createdAccount: true,
            prefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID
        ))
        try BrewMDMInstallLifecycle(
            serviceSystem: LifecycleServiceSystemFixture(),
            ownershipSystem: LifecycleOwnershipSystemFixture(),
            stateStore: state,
            commandPathShim: BrewCommandPathShimLifecycle(probe: probe, files: files),
            commandPathShimFailureRecorder: { failures.record($0) }
        ).install()

        #expect(failures.messages.isEmpty)
        #expect(files.events.contains("marker:available"))
        #expect(files.events.last == "activate")
    }

    @Test("HOME provisioning and malformed version failures remain unavailable")
    func probeFailuresCannotActivate() throws {
        let signing = ShimSigningInfoFixture()
        let unsafeHome = try ShimProbeHomeParentFixture(mode: 0o775)
        let unsafeAuthority = unsafeHome.authority()
        let homeFailure = DarwinBrewCommandPathShimProbe(
            signingInfo: signing,
            observerURL: URL(fileURLWithPath: "/fixed/observer"),
            verifyObserver: { _, _ in true },
            versionOutput: {
                try DarwinBrewCommandPathShimProbe.fixedNativeVersionOutput(
                    home: unsafeAuthority
                )
            },
            detectsExternalManager: { _ in false }
        )
        let homeFiles = ShimFileSystemFixture()
        #expect(try BrewCommandPathShimLifecycle(
            probe: homeFailure,
            files: homeFiles
        ).reconcile() == .collisionCheckUnavailable)
        #expect(!homeFiles.events.contains("activate"))

        let malformed = DarwinBrewCommandPathShimProbe(
            signingInfo: signing,
            observerURL: URL(fileURLWithPath: "/fixed/observer"),
            verifyObserver: { _, _ in true },
            versionOutput: { Data("not-a-version".utf8) },
            detectsExternalManager: { _ in throw LifecycleFixtureError.shim }
        )
        let malformedFiles = ShimFileSystemFixture()
        #expect(try BrewCommandPathShimLifecycle(
            probe: malformed,
            files: malformedFiles
        ).reconcile() == .collisionCheckUnavailable)
        #expect(!malformedFiles.events.contains("activate"))
    }

    @Test("shim runtime status requires the fixed marker and every active asset")
    func shimRuntimeStatusReadsBackFixedAssets() throws {
        let fixture = try ShimRootFixture()
        let launcher = Data("#!/bin/sh\nexec /opt/homebrew/bin/brew \"$@\"\n".utf8)
        try fixture.write("Library/Application Support/BrewMDM/brew-command-launcher", launcher, mode: 0o755)
        try fixture.write("Library/Application Support/BrewMDM/brewmdm-command-observer", Data("observer".utf8), mode: 0o755)
        let files = try fixture.fileSystem()
        try files.atomicallyInstallLauncher(launcher)
        try files.atomicallyWriteMarker(BrewCommandPathShimStatus.available.markerBytes)
        try files.reconcileHandoffRuntimeDirectory()
        try files.atomicallyActivatePath(Data("/opt/brewmdm/bin\n/opt/homebrew/bin\n".utf8))

        #expect(try fixture.read("Library/Application Support/BrewMDM/brew-command-path-shim-state.v1") == BrewCommandPathShimStatus.available.markerBytes)
        #expect(try files.validateObserverAndTemplate() == launcher)
        #expect(try fixture.read("opt/brewmdm/bin/brew") == launcher)
        #expect(try fixture.read("private/etc/paths.d/00-brewmdm") == Data("/opt/brewmdm/bin\n/opt/homebrew/bin\n".utf8))
        #expect(try fixture.mode("private/var/db/brewmdm-runtime") == 0o771)
        #expect(try fixture.owner("private/var/db/brewmdm-runtime") == getuid())
        #expect(try fixture.group("private/var/db/brewmdm-runtime") == getgid())
        #expect(files.userOriginStatus() == .available)

        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("opt/brewmdm/bin/brew"))
        #expect(files.userOriginStatus() == .shimInvalid)

        try files.atomicallyWriteMarker(BrewCommandPathShimStatus.externalManagerPresent.markerBytes)
        #expect(files.userOriginStatus() == .externalManagerPresent)
    }

    @Test("bounded version output drains an oversized pipe without retaining it")
    func boundedVersionOutputDrainsOverflow() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "head -c 131072 /dev/zero"]
        process.environment = [:]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        #expect(throws: POSIXError.self) {
            try DarwinBrewCommandPathShimProbe.boundedOutput(
                from: process,
                maximumBytes: 64 * 1024,
                timeout: .seconds(2)
            )
        }
    }

    @Test("bounded version output rejects nonzero exit and timeout")
    func boundedVersionOutputRejectsFailureAndTimeout() throws {
        let failed = Process()
        failed.executableURL = URL(fileURLWithPath: "/usr/bin/false")
        failed.environment = [:]
        failed.standardInput = FileHandle.nullDevice
        failed.standardError = FileHandle.nullDevice
        #expect(throws: POSIXError.self) {
            try DarwinBrewCommandPathShimProbe.boundedOutput(
                from: failed,
                maximumBytes: 1024,
                timeout: .seconds(1)
            )
        }

        let timedOut = Process()
        timedOut.executableURL = URL(fileURLWithPath: "/bin/sleep")
        timedOut.arguments = ["5"]
        timedOut.environment = [:]
        timedOut.standardInput = FileHandle.nullDevice
        timedOut.standardError = FileHandle.nullDevice
        #expect(throws: POSIXError.self) {
            try DarwinBrewCommandPathShimProbe.boundedOutput(
                from: timedOut,
                maximumBytes: 1024,
                timeout: .milliseconds(10)
            )
        }
    }

    @Test("optional shim failure cannot roll back the committed core install")
    func shimFailureLeavesCoreInstallCommitted() throws {
        let state = LifecycleStateStoreFixture(state: nil)
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false)
        let failures = FailureMessageFixture()

        try BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state,
            commandPathShim: FailingShimFixture(),
            commandPathShimFailureRecorder: { failures.record($0) }
        ).install()

        #expect(!state.isAbsent)
        #expect(try state.read().createdAccount)
        #expect(try service.inspectBrewMDMServiceAccount() == .exact)
        #expect(service.removalCalls == 0)
        #expect(ownership.isMigrated)
        #expect(ownership.restoredSnapshot == nil)
        #expect(failures.messages == [
            "event=command-path-shim-reconciliation-failed error-type=LifecycleFixtureError"
        ])
    }

    @Test("the installed brew routes writes even behind leading options, without treating read operands as verbs")
    func installedLauncherRoutesLocalWrites() throws {
        let fixture = try ShimRootFixture()
        let template = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/BrewCommandPathShim/brew-command-launcher")
        let support = "Library/Application Support/BrewMDM"
        // Relocate only the three executable paths. Install via the real lifecycle,
        // then use the resulting paths.d order, not a direct call to the template.
        var launcher = try String(contentsOf: template, encoding: .utf8)
        for path in ["/\(support)/brewmdm-command-observer", "/usr/local/bin/brewmdm", "/opt/homebrew/bin/brew"] {
            try #require(launcher.contains(path))
            launcher = launcher.replacingOccurrences(of: path, with: fixture.root.path + path)
        }
        try fixture.write("\(support)/brew-command-launcher", Data(launcher.utf8), mode: 0o755)
        try fixture.write("\(support)/brewmdm-command-observer", Data("#!/bin/sh\nexit 1\n".utf8), mode: 0o755)
        let status = try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .absent), files: fixture.fileSystem()
        ).reconcile()
        try #require(status == .available)
        for directory in ["opt/homebrew", "opt/homebrew/bin", "usr", "usr/local", "usr/local/bin"] {
            try fixture.makeDirectory(directory, mode: 0o755)
        }
        let native = """
        #!/bin/sh
        case "$*" in
            '--verbose list upgrade') echo native-read ;;
            *) echo 'not writable: sudo chown' >&2; exit 73 ;;
        esac
        """
        let cli = """
        #!/bin/sh
        printf '<%s>' "$@"
        case "$*" in
            'brew update'|'brew upgrade') exit 0 ;;
            *) exit 1 ;;
        esac
        """
        try fixture.write("opt/homebrew/bin/brew", Data(native.utf8), mode: 0o755)
        try fixture.write("usr/local/bin/brewmdm", Data(cli.utf8), mode: 0o755)
        let activation = try fixture.read("private/etc/paths.d/00-brewmdm")
        let directories = try #require(String(data: activation, encoding: .utf8))
        let path = directories.split(separator: "\n")
            .map { fixture.root.path + String($0) }.joined(separator: ":")
        func invoke(_ arguments: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", #"brew "$@" 2>&1; printf ':%s' "$?""#, "fixture"] + arguments
            process.environment = ["PATH": path, "HOME": fixture.root.path]
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            // This test needs the shell's exit and output. A separate pipe reader
            // on the global queue can still be waiting to start after the exit.
            let name = "launcher-output-" + UUID().uuidString
            try fixture.write(name, Data(), mode: 0o600)
            let output = try FileHandle(forUpdating: fixture.root.appendingPathComponent(name))
            defer { try? output.close() }
            process.standardOutput = output
            let exited = DispatchSemaphore(value: 0)
            try process.run()
            Thread.detachNewThread {
                process.waitUntilExit()
                exited.signal()
            }
            guard exited.wait(timeout: .now() + .seconds(5)) == .success else {
                process.terminate()
                throw POSIXError(.ETIMEDOUT)
            }
            try #require(process.terminationReason == .exit && process.terminationStatus == 0)
            try output.seek(toOffset: 0)
            let bytes = try #require(try output.read(upToCount: 4097))
            try #require(bytes.count <= 4096)
            return try #require(String(data: bytes, encoding: .utf8))
        }
        #expect(try invoke(["update"]) == "<brew><update>:0")
        #expect(try invoke(["upgrade"]) == "<brew><upgrade>:0")
        #expect(try invoke(["install", "fixture-denied"]) == "<brew><install><fixture-denied>:1")
        #expect(try invoke(["--verbose", "-d", "upgrade"]) == "<brew><--verbose><-d><upgrade>:1")
        #expect(try invoke(["-v", "rm", "two words"]) == "<brew><-v><rm><two words>:1")
        #expect(try invoke(["--verbose", "list", "upgrade"]) == "native-read\n:0")
        #expect(try invoke(["-S", "install"]) == "<brew><-S><install>:1")
        #expect(try invoke(["--verbose", "-S", "install"]) == "<brew><--verbose><-S><install>:1")
    }

    @Test("descriptor-relative shim writes exact root-owned metadata and bytes")
    func descriptorRelativeShimWritesAndReadsBack() throws {
        let fixture = try ShimRootFixture()
        let launcher = Data("#!/bin/sh\nexec /opt/homebrew/bin/brew \"$@\"\n".utf8)
        try fixture.write("Library/Application Support/BrewMDM/brew-command-launcher", launcher, mode: 0o755)
        try fixture.write("Library/Application Support/BrewMDM/brewmdm-command-observer", Data("observer".utf8), mode: 0o755)
        let files = try fixture.fileSystem()

        #expect(try files.validateObserverAndTemplate() == launcher)
        try files.atomicallyInstallLauncher(launcher)
        try files.atomicallyWriteMarker(BrewCommandPathShimStatus.available.markerBytes)
        try files.reconcileHandoffRuntimeDirectory()
        let pathBytes = Data("/opt/brewmdm/bin\n/opt/homebrew/bin\n".utf8)
        try files.atomicallyActivatePath(pathBytes)

        #expect(try fixture.read("opt/brewmdm/bin/brew") == launcher)
        #expect(try fixture.read("Library/Application Support/BrewMDM/brew-command-path-shim-state.v1") == BrewCommandPathShimStatus.available.markerBytes)
        #expect(try fixture.read("private/etc/paths.d/00-brewmdm") == pathBytes)
        #expect(try fixture.mode("opt/brewmdm/bin/brew") == 0o755)
        #expect(try fixture.mode("private/etc/paths.d/00-brewmdm") == 0o644)
        #expect(try fixture.owner("opt/brewmdm/bin/brew") == getuid())
        #expect(try fixture.group("opt/brewmdm/bin/brew") == getgid())
        #expect(try fixture.mode("private/var/db/brewmdm-runtime") == 0o771)
        #expect(try fixture.owner("private/var/db/brewmdm-runtime") == getuid())
        #expect(try fixture.group("private/var/db/brewmdm-runtime") == getgid())
    }

    @Test("observer validation accepts a packaged executable larger than the bounded asset read")
    func observerValidationDoesNotReadExecutableBytes() throws {
        let fixture = try ShimRootFixture()
        let launcher = Data("#!/bin/sh\nexec /opt/homebrew/bin/brew \"$@\"\n".utf8)
        try fixture.write(
            "Library/Application Support/BrewMDM/brew-command-launcher",
            launcher,
            mode: 0o755
        )
        try fixture.write(
            "Library/Application Support/BrewMDM/brewmdm-command-observer",
            Data(repeating: 0, count: 1024 * 1024 + 1),
            mode: 0o755
        )

        #expect(try fixture.fileSystem().validateObserverAndTemplate() == launcher)
    }

    @Test("user-origin status accepts a packaged observer larger than the bounded asset read")
    func userOriginStatusDoesNotReadObserverBytes() throws {
        let fixture = try ShimRootFixture()
        let launcher = Data("#!/bin/sh\nexec /opt/homebrew/bin/brew \"$@\"\n".utf8)
        try fixture.write(
            "Library/Application Support/BrewMDM/brew-command-launcher",
            launcher,
            mode: 0o755
        )
        try fixture.write(
            "Library/Application Support/BrewMDM/brewmdm-command-observer",
            Data(repeating: 0, count: 1024 * 1024 + 1),
            mode: 0o755
        )
        let files = try fixture.fileSystem()
        try files.atomicallyInstallLauncher(launcher)
        try files.atomicallyWriteMarker(BrewCommandPathShimStatus.available.markerBytes)
        try files.reconcileHandoffRuntimeDirectory()
        try files.atomicallyActivatePath(Data("/opt/brewmdm/bin\n/opt/homebrew/bin\n".utf8))

        #expect(files.userOriginStatus() == .available)
    }

    @Test("shim validation rejects set-ID assets")
    func shimValidationRejectsSetIDAssets() throws {
        let fixture = try ShimRootFixture()
        try fixture.write("Library/Application Support/BrewMDM/brew-command-launcher", Data("launcher".utf8), mode: 0o755)
        try fixture.write("Library/Application Support/BrewMDM/brewmdm-command-observer", Data("observer".utf8), mode: 0o4755)
        let files = try fixture.fileSystem()

        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            _ = try files.validateObserverAndTemplate()
        }
    }

    @Test("descriptor-relative shim refuses a hostile parent symlink")
    func descriptorRelativeShimRefusesParentSymlink() throws {
        let fixture = try ShimRootFixture()
        let outside = fixture.root.deletingLastPathComponent()
            .appendingPathComponent("outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("opt"),
            withDestinationURL: outside
        )
        let files = try fixture.fileSystem()

        #expect(throws: (any Error).self) {
            try files.atomicallyInstallLauncher(Data("launcher".utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("brewmdm/bin/brew").path))
    }

    // Every other test in this suite injects a temporary root it created
    // itself, so each parent is owned by the test user with the exact gid the
    // walker expects. That hides the whole class of defect this test exists
    // for: `/Library/Application Support` is `root:admin` on stock macOS, and
    // a walker demanding gid equality rejects every path beneath it before it
    // ever reaches the target file. Exercise the real fixed paths instead.
    @Test("production fixed paths are structurally valid on a real macOS filesystem")
    func productionFixedPathsAreStructurallyValid() throws {
        // Real root and the production root-owned expectation, which is what
        // the walk is judged against. Only the runtime group is injected: it
        // is resolved with `getgrnam("brewmdm")`, which exists on an enrolled
        // endpoint and not on a build machine, and it is read on the
        // activation path this test never reaches.
        let files = try DarwinBrewCommandPathShimFileSystem(
            runtimeUserID: getuid(),
            runtimeGroupID: getgid(),
            legacyRuntimeParentGroupID: getgid()
        )

        // Asserts the parent walk alone. Reading this through
        // `userOriginStatus()` would conflate it with the state of the shim
        // assets, so the test could pass or fail for reasons unrelated to the
        // invariant -- the same blindness the injected-root fixtures have.
        try files.validateInstallPathParents()
        try files.validateHandoffRuntimeParent()
    }

    @Test("runtime provisioning refuses a writable fixed parent")
    func runtimeProvisioningRefusesWritableFixedParent() throws {
        let fixture = try ShimRootFixture()
        try fixture.setMode("private/var/db", 0o775)

        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            try fixture.fileSystem().reconcileHandoffRuntimeDirectory()
        }
    }

    @Test("runtime provisioning refuses a set-ID fixed ancestor")
    func runtimeProvisioningRefusesSetIDAncestor() throws {
        let fixture = try ShimRootFixture()
        try fixture.setMode("private/var/db", 0o2755)

        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            try fixture.fileSystem().reconcileHandoffRuntimeDirectory()
        }
    }

    @Test("runtime provisioning rejects an unsafe injected root anchor")
    func runtimeProvisioningRejectsUnsafeRootAnchor() throws {
        let fixture = try ShimRootFixture()
        guard chmod(fixture.root.path, 0o777) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }

        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            try fixture.fileSystem().reconcileHandoffRuntimeDirectory()
        }
    }

    @Test("runtime provisioning refuses a substituted leaf without following it")
    func runtimeProvisioningRefusesSubstitutedLeaf() throws {
        let fixture = try ShimRootFixture()
        let outside = fixture.root.deletingLastPathComponent()
            .appendingPathComponent("outside-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("private/var/db/brewmdm-runtime"),
            withDestinationURL: outside
        )

        #expect(throws: (any Error).self) {
            try fixture.fileSystem().reconcileHandoffRuntimeDirectory()
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test("runtime provisioning rejects set-ID state instead of repairing it")
    func runtimeProvisioningRejectsSetIDState() throws {
        let fixture = try ShimRootFixture()
        try fixture.makeDirectory("private/var/db/brewmdm-runtime", mode: 0o2771)

        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            try fixture.fileSystem().reconcileHandoffRuntimeDirectory()
        }
        #expect(try fixture.mode("private/var/db/brewmdm-runtime") == 0o2771)
    }

    @Test("runtime provisioning rejects unexpected service-group ownership")
    func runtimeProvisioningRejectsUnexpectedGroup() throws {
        let fixture = try ShimRootFixture()
        try fixture.makeDirectory("private/var/db/brewmdm-runtime", mode: 0o771)

        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            try fixture.fileSystem(runtimeGroupID: getgid() + 1)
                .reconcileHandoffRuntimeDirectory()
        }
    }

    @Test("unsafe runtime state degrades unavailable without activating the shim")
    func unsafeRuntimeStateDegradesWithoutActivation() throws {
        let fixture = try ShimRootFixture()
        let launcher = Data("#!/bin/sh\nexec /opt/homebrew/bin/brew \"$@\"\n".utf8)
        try fixture.write(
            "Library/Application Support/BrewMDM/brew-command-launcher",
            launcher,
            mode: 0o755
        )
        try fixture.write(
            "Library/Application Support/BrewMDM/brewmdm-command-observer",
            Data("observer".utf8),
            mode: 0o755
        )
        try fixture.makeDirectory("private/var/db/brewmdm-runtime", mode: 0o755)

        let status = try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .absent),
            files: fixture.fileSystem()
        ).reconcile()

        #expect(status == .collisionCheckUnavailable)
        #expect(try fixture.read(
            "Library/Application Support/BrewMDM/brew-command-path-shim-state.v1"
        ) == BrewCommandPathShimStatus.collisionCheckUnavailable.markerBytes)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent("private/etc/paths.d/00-brewmdm").path
        ))
        #expect(try fixture.mode("private/var/db/brewmdm-runtime") == 0o755)
    }

    @Test("legacy runtime cleanup retires only the exact old directory")
    func legacyRuntimeCleanupRetiresExactDirectory() throws {
        let fixture = try ShimRootFixture()
        try fixture.makeDirectory("private/var/run/brewmdm", mode: 0o771)
        let socket = try BrewCommandObservationSocket(
            path: fixture.root.appendingPathComponent(
                "private/var/run/brewmdm/command-observation.v1.sock"
            ).path
        )
        defer { socket.close() }
        let files = try fixture.fileSystem()

        try files.retireLegacyHandoffRuntimeDirectory()

        #expect(try fixture.mode("private/var/run/brewmdm") == 0o700)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(
            "private/var/run/brewmdm/command-observation.v1.sock"
        ).path))
    }

    @Test("legacy runtime cleanup refuses a substituted old directory")
    func legacyRuntimeCleanupRefusesSubstitution() throws {
        let fixture = try ShimRootFixture()
        let outside = fixture.root.deletingLastPathComponent()
            .appendingPathComponent("outside-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("private/var/run/brewmdm"),
            withDestinationURL: outside
        )

        #expect(throws: BrewCommandPathShimFileSystemError.unsafePath) {
            try fixture.fileSystem().retireLegacyHandoffRuntimeDirectory()
        }
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }

    @Test("legacy retirement rejects final pathname substitution after descriptor cleanup")
    func legacyRuntimeRetirementRejectsFinalPathSubstitution() throws {
        let fixture = try ShimRootFixture()
        try fixture.makeDirectory("private/var/run/brewmdm", mode: 0o771)
        try fixture.makeDirectory("private/var/run/brewmdm-replacement", mode: 0o700)
        let legacy = fixture.root.appendingPathComponent("private/var/run/brewmdm")
        let held = fixture.root.appendingPathComponent("private/var/run/brewmdm-held")
        let replacement = fixture.root.appendingPathComponent(
            "private/var/run/brewmdm-replacement"
        )
        let files = try fixture.fileSystem(
            legacyRetirementBeforeFinalReadback: {
                guard rename(legacy.path, held.path) == 0,
                      rename(replacement.path, legacy.path) == 0
                else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            }
        )

        #expect(throws: BrewCommandPathShimFileSystemError.readbackFailed) {
            try files.retireLegacyHandoffRuntimeDirectory()
        }
        #expect(try fixture.mode("private/var/run/brewmdm") == 0o700)
        #expect(try fixture.mode("private/var/run/brewmdm-held") == 0o700)
    }

    @Test("a group-writable parent directory is still refused")
    func groupWritableParentIsRefused() throws {
        let fixture = try ShimRootFixture()
        try fixture.setMode("Library/Application Support", 0o775)
        let files = try fixture.fileSystem()

        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            try files.atomicallyWriteMarker(BrewCommandPathShimStatus.available.markerBytes)
        }
    }

    @Test("an other-writable parent directory is still refused")
    func otherWritableParentIsRefused() throws {
        let fixture = try ShimRootFixture()
        try fixture.setMode("Library/Application Support", 0o757)
        let files = try fixture.fileSystem()

        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            try files.atomicallyWriteMarker(BrewCommandPathShimStatus.available.markerBytes)
        }
    }

    // `installLocked` calls `reconcile()` last, after the core transaction has
    // committed, and documents the shim as optional. PackageKit has already
    // shoved the payload by then, so a throw here fails the package install
    // and leaves the receipt and the binaries disagreeing.
    @Test("an unavailable shim whose marker write fails does not throw")
    func unavailableShimSurvivesAFailedMarkerWrite() throws {
        let files = MarkerFailingShimFileSystemFixture()
        let shim = BrewCommandPathShimLifecycle(
            probe: ThrowingShimProbeFixture(),
            files: files
        )

        #expect(try shim.reconcile() == .collisionCheckUnavailable)
        #expect(files.events == ["legacy-runtime-removal", "deactivate", "marker-attempted"])
    }

    // The marker write is the fail-safe half and must not be skipped because
    // deactivation threw: the previous run's marker would survive, and a stale
    // `available` marker makes `userOriginStatus()` report an active shim that
    // this reconciliation has just decided must not be active.
    @Test("a failed deactivation still records the marker")
    func failedDeactivationStillRecordsTheMarker() throws {
        let files = DeactivationFailingShimFileSystemFixture()
        let shim = BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .externalManagerPresent),
            files: files
        )

        #expect(try shim.reconcile() == .collisionCheckUnavailable)
        #expect(files.events == [
            "legacy-runtime-removal",
            "deactivate-failed",
            "marker:external-manager-present",
        ])
    }

    @Test("shim uninstall handles both current and legacy runtime directories")
    func shimUninstallHandlesBothRuntimeDirectories() throws {
        let files = ShimFileSystemFixture()

        try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .unavailable(.collisionProbeUnavailable)),
            files: files
        ).uninstallToTombstone()

        #expect(files.events == [
            "deactivate",
            "tombstone",
            "runtime-directory-removal",
            "legacy-runtime-removal",
        ])
    }

    @Test("shim uninstall with missing service identities accepts only absent runtime state")
    func shimUninstallWithMissingServiceIdentityFailsClosedOnRuntimeState() throws {
        let absent = try ShimRootFixture()
        let absentFiles = try DarwinBrewCommandPathShimFileSystem(
            root: absent.root,
            expectedUserID: getuid(),
            expectedGroupID: getgid(),
            runtimeUserID: uid_t.max,
            runtimeGroupID: gid_t.max,
            legacyRuntimeParentGroupID: getgid()
        )
        try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .unavailable(.collisionProbeUnavailable)),
            files: absentFiles
        ).uninstallToTombstone()

        let survivingRuntime = try ShimRootFixture()
        try survivingRuntime.makeDirectory("private/var/db/brewmdm-runtime", mode: 0o771)
        let refusingFiles = try DarwinBrewCommandPathShimFileSystem(
            root: survivingRuntime.root,
            expectedUserID: getuid(),
            expectedGroupID: getgid(),
            runtimeUserID: uid_t.max,
            runtimeGroupID: gid_t.max,
            legacyRuntimeParentGroupID: getgid()
        )
        #expect(throws: BrewCommandPathShimFileSystemError.invalidMetadata) {
            try BrewCommandPathShimLifecycle(
                probe: ShimProbeFixture(collision: .unavailable(.collisionProbeUnavailable)),
                files: refusingFiles
            ).uninstallToTombstone()
        }
    }
}

private final class DeactivationFailingShimFileSystemFixture:
    BrewCommandPathShimFileSystem,
    @unchecked Sendable
{
    var events: [String] = []
    func deactivateActivation() throws {
        events.append("deactivate-failed")
        throw BrewCommandPathShimFileSystemError.unsafePath
    }
    func validateObserverAndTemplate() throws -> Data { Data("launcher".utf8) }
    func atomicallyInstallLauncher(_: Data) throws {}
    func atomicallyWriteMarker(_ bytes: Data) throws {
        let status = BrewCommandPathShimStatus.allCasesForTests.first { $0.markerBytes == bytes }
        events.append("marker:\(status?.rawValue ?? "invalid")")
    }
    func retireLegacyHandoffRuntimeDirectory() throws {
        events.append("legacy-runtime-removal")
    }
    func reconcileHandoffRuntimeDirectory() throws {}
    func removeHandoffRuntimeDirectory() throws {}
    func atomicallyActivatePath(_: Data) throws {}
    func uninstallToForwardingTombstone() throws {}
}

private final class MarkerFailingShimFileSystemFixture:
    BrewCommandPathShimFileSystem,
    @unchecked Sendable
{
    var events: [String] = []
    func deactivateActivation() throws { events.append("deactivate") }
    func validateObserverAndTemplate() throws -> Data { Data("launcher".utf8) }
    func atomicallyInstallLauncher(_: Data) throws {}
    func atomicallyWriteMarker(_: Data) throws {
        events.append("marker-attempted")
        throw BrewCommandPathShimFileSystemError.invalidMetadata
    }
    func retireLegacyHandoffRuntimeDirectory() throws {
        events.append("legacy-runtime-removal")
    }
    func reconcileHandoffRuntimeDirectory() throws {}
    func removeHandoffRuntimeDirectory() throws {}
    func atomicallyActivatePath(_: Data) throws {}
    func uninstallToForwardingTombstone() throws {}
}

final class ShimFixture: BrewCommandPathShimReconciling, @unchecked Sendable {
    var events: [String] = []
    func reconcile(recordFailure: (BrewCommandPathShimFailure) -> Void) throws -> BrewCommandPathShimStatus {
        events.append("reconcile")
        return .available
    }
    func uninstallToTombstone() throws { events.append("tombstone") }
}

private final class ShimFactoryFixture: @unchecked Sendable {
    var callCount = 0
    var serviceStates: [BrewMDMServiceAccountState] = []
}

private struct FailingShimFixture: BrewCommandPathShimReconciling {
    func reconcile(recordFailure: (BrewCommandPathShimFailure) -> Void) throws -> BrewCommandPathShimStatus {
        throw LifecycleFixtureError.shim
    }
    func uninstallToTombstone() throws {}
}

private final class FailureMessageFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ message: String) {
        lock.lock()
        recorded.append(message)
        lock.unlock()
    }
}

private struct ShimProbeFixture: BrewCommandPathShimProbe {
    let result: BrewCommandPathShimCollision
    init(collision: BrewCommandPathShimCollision) { result = collision }
    func collision() throws -> BrewCommandPathShimCollision { result }
}

private struct ThrowingShimProbeFixture: BrewCommandPathShimProbe {
    func collision() throws -> BrewCommandPathShimCollision { throw LifecycleFixtureError.shim }
}

private struct ShimSigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo {
        BrewMDMSelfSigningInfo(
            teamIdentifier: "TEAMID",
            bundleIdentifier: "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).install-lifecycle"
        )
    }
}

private final class ShimFileSystemFixture: BrewCommandPathShimFileSystem, @unchecked Sendable {
    var events: [String] = []
    func deactivateActivation() throws { events.append("deactivate") }
    func validateObserverAndTemplate() throws -> Data {
        events.append("validate")
        return Data("launcher".utf8)
    }
    func atomicallyInstallLauncher(_: Data) throws { events.append("launcher") }
    func atomicallyWriteMarker(_ bytes: Data) throws {
        let status = BrewCommandPathShimStatus.allCasesForTests.first { $0.markerBytes == bytes }
        events.append("marker:\(status?.rawValue ?? "invalid")")
    }
    func retireLegacyHandoffRuntimeDirectory() throws {
        events.append("legacy-runtime-removal")
    }
    func reconcileHandoffRuntimeDirectory() throws { events.append("runtime-directory") }
    func removeHandoffRuntimeDirectory() throws { events.append("runtime-directory-removal") }
    func atomicallyActivatePath(_: Data) throws { events.append("activate") }
    func uninstallToForwardingTombstone() throws { events.append("tombstone") }
}

private extension BrewCommandPathShimStatus {
    static let allCasesForTests: [Self] = [
        .available,
        .externalManagerPresent,
        .collisionCheckUnavailable,
    ]
}

private final class ShimProbeHomeParentFixture {
    let parent: URL

    init(mode: mode_t = 0o755) throws {
        var template = Array("/private/tmp/brewmdm-probe-home.XXXXXX".utf8CString)
        let createdPath = template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let created = mkdtemp(buffer.baseAddress) else { return nil }
            return String(cString: created)
        }
        guard let createdPath else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        parent = URL(fileURLWithPath: createdPath, isDirectory: true)
        guard chown(parent.path, geteuid(), getegid()) == 0,
              chmod(parent.path, mode) == 0
        else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    deinit { try? FileManager.default.removeItem(at: parent) }

    func authority(
        beforeIdentityReadback: @escaping @Sendable () throws -> Void = {}
    ) -> DarwinBrewCommandPathShimProbeHome {
        DarwinBrewCommandPathShimProbeHome(
            parent: parent,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            beforeIdentityReadback: beforeIdentityReadback
        )
    }

    func makeDirectory(_ url: URL, mode: mode_t) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, mode) == 0
        else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func mode(at url: URL) throws -> mode_t { try metadata(at: url).st_mode & 0o7777 }
    func owner(at url: URL) throws -> uid_t { try metadata(at: url).st_uid }
    func group(at url: URL) throws -> gid_t { try metadata(at: url).st_gid }
    func inode(at url: URL) throws -> ino_t { try metadata(at: url).st_ino }

    /// The shape found in leftover probe homes on installed Macs: Homebrew's
    /// default cache directory as a chain of empty 0755 directories. A smaller
    /// depth leaves the chain an interrupted cleanup only partly removed.
    static func makeHomebrewCacheChain(in home: URL, depth: Int = 3) throws {
        var directory = home
        for name in ["Library", "Caches", "Homebrew"].prefix(depth) {
            directory.appendPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            guard chmod(directory.path, 0o755) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
    }

    /// What an earlier probe run of Homebrew left on an installed Mac: a small
    /// 0600 file, Library/Caches/Homebrew/tool-selection/git, under 0755 directories.
    /// With `library: false` the chain starts at `Caches` instead of `Library`.
    static func makeStaleHomebrewCacheContent(in home: URL, library: Bool = true) throws {
        var directory = home
        for name in (library ? ["Library"] : []) + ["Caches", "Homebrew", "tool-selection"] {
            directory.appendPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            guard chmod(directory.path, 0o755) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        let file = directory.appendingPathComponent("git")
        guard FileManager.default.createFile(atPath: file.path, contents: Data("stale".utf8)),
              chmod(file.path, 0o600) == 0
        else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    private func metadata(at url: URL) throws -> stat {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return value
    }
}

private final class ShimRootFixture {
    let root: URL

    init() throws {
        var template = Array("/tmp/brewmdm-shim.XXXXXX".utf8CString)
        let createdPath = template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let created = mkdtemp(buffer.baseAddress) else { return nil }
            return String(cString: created)
        }
        guard let createdPath else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        root = URL(fileURLWithPath: createdPath, isDirectory: true)
        guard chown(root.path, getuid(), getgid()) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        for relative in [
            "Library",
            "Library/Application Support",
            "Library/Application Support/BrewMDM",
            "private",
            "private/etc",
            "private/etc/paths.d",
            "private/var",
            "private/var/db",
            "private/var/run",
        ] {
            let url = root.appendingPathComponent(relative, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            let mode: mode_t = relative == "private/var/run" ? 0o775 : 0o755
            guard chown(url.path, getuid(), getgid()) == 0,
                  chmod(url.path, mode) == 0
            else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func fileSystem(
        runtimeGroupID: gid_t = getgid(),
        legacyRetirementBeforeFinalReadback: @escaping @Sendable () throws -> Void = {}
    ) throws -> DarwinBrewCommandPathShimFileSystem {
        try DarwinBrewCommandPathShimFileSystem(
            root: root,
            expectedUserID: getuid(),
            expectedGroupID: getgid(),
            runtimeUserID: getuid(),
            runtimeGroupID: runtimeGroupID,
            legacyRuntimeParentGroupID: getgid(),
            legacyRetirementBeforeFinalReadback: legacyRetirementBeforeFinalReadback
        )
    }

    func makeDirectory(_ relative: String, mode: mode_t) throws {
        let url = root.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chown(url.path, getuid(), getgid()) == 0,
              chmod(url.path, mode) == 0
        else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    func write(_ relative: String, _ bytes: Data, mode: mode_t) throws {
        let url = root.appendingPathComponent(relative)
        try bytes.write(to: url)
        guard chmod(url.path, mode) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func read(_ relative: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(relative))
    }

    func setMode(_ relative: String, _ mode: mode_t) throws {
        let path = root.appendingPathComponent(relative).path
        guard Darwin.chmod(path, mode) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    func mode(_ relative: String) throws -> mode_t { try metadata(relative).st_mode & 0o7777 }
    func owner(_ relative: String) throws -> uid_t { try metadata(relative).st_uid }
    func group(_ relative: String) throws -> gid_t { try metadata(relative).st_gid }

    private func metadata(_ relative: String) throws -> stat {
        var value = stat()
        guard lstat(root.appendingPathComponent(relative).path, &value) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return value
    }
}

enum LifecycleFixtureError: Error {
    case removeAccount
    case writeState
    case shim
}

private final class LifecycleDeviceIdentityKeyFixture:
    BrewMDMDeviceIdentityKeyRemoving,
    @unchecked Sendable
{
    private(set) var isPresent: Bool
    private(set) var removalCalls = 0

    init(isPresent: Bool) {
        self.isPresent = isPresent
    }

    func removeDeviceIdentityKeyIfPresent() throws {
        removalCalls += 1
        isPresent = false
    }
}

final class LifecycleServiceSystemFixture: BrewMDMServiceAccountSystem, @unchecked Sendable {
    private let events: LifecycleUninstallEvents?
    var removalError: (any Error)?
    var removeRecords: (() throws -> Void)?
    private let stateAfterRemovalFailure: BrewMDMServiceAccountState?
    private var state: BrewMDMServiceAccountState
    private(set) var createCalls = 0
    private(set) var removalCalls = 0
    private(set) var rollbackCalls = 0
    /// What the next inspection reports once creation has returned. Anything but
    /// `.exact` models an account the independent readback cannot confirm.
    var stateAfterCreation: BrewMDMServiceAccountState = .exact

    init(
        initialState: BrewMDMServiceAccountState = .exact,
        removalError: LifecycleFixtureError? = nil,
        stateAfterRemovalFailure: BrewMDMServiceAccountState? = nil,
        events: LifecycleUninstallEvents? = nil
    ) {
        state = initialState
        self.removalError = removalError
        self.stateAfterRemovalFailure = stateAfterRemovalFailure
        self.events = events
    }

    func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState { state }

    func createBrewMDMServiceAccount() throws -> BrewMDMServiceAccountCreationReceipt {
        createCalls += 1
        let before = state
        state = stateAfterCreation
        let rollback = {
            self.rollbackCalls += 1
            self.state = before
        }
        return before == .absent ? .fresh(rollback: rollback) : .recovered(rollback: rollback)
    }

    func removeBrewMDMServiceAccountIfExact() throws {
        removalCalls += 1
        events?.append("service-account-removal")
        if let removalError {
            if let stateAfterRemovalFailure { state = stateAfterRemovalFailure }
            throw removalError
        }
        try removeRecords?()
        state = .absent
    }
}

final class LifecycleUninstallEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var values: [String] { lock.withLock { stored } }
    func append(_ value: String) { lock.withLock { stored.append(value) } }
}

private struct LifecycleEndpointLogStatusArtifactRemover:
    BrewMDMEndpointLogStatusArtifactRemoving,
    Sendable
{
    let events: LifecycleUninstallEvents
    func removeEndpointLogStatusArtifacts() throws {
        events.append("endpoint-log-status-removal")
    }
}

final class LifecycleOwnershipSystemFixture: HomebrewOwnershipMigrationSystem, @unchecked Sendable {
    private(set) var isMigrated = true
    private(set) var applyCalls = 0
    private(set) var restoredSnapshot: HomebrewOwnershipSnapshot?
    private let includesPostMigrationEntry: Bool
    private let addsEntryAfterRestore: Bool
    private let resolvesNamesAfterRestore: Bool
    private let stableDeviceID: UInt64
    private let mutationStableDeviceID: UInt64?
    private let boundIdentityStableDeviceID: UInt64?
    private let boundVolumeUUID: UUID
    private let boundInspectionFails: Bool
    private let includesBrewExecutable: Bool
    private let failApply: Bool
    private let failRestore: Bool
    private var currentOverride: HomebrewOwnershipSnapshot?

    init(
        initiallyMigrated: Bool = true,
        includesPostMigrationEntry: Bool = false,
        addsEntryAfterRestore: Bool = false,
        resolvesNamesAfterRestore: Bool = false,
        stableDeviceID: UInt64 = 1,
        mutationStableDeviceID: UInt64? = nil,
        boundIdentityStableDeviceID: UInt64? = nil,
        boundVolumeUUID: UUID = UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)),
        boundInspectionFails: Bool = false,
        includesBrewExecutable: Bool = true,
        failApply: Bool = false,
        failRestore: Bool = false
    ) {
        isMigrated = initiallyMigrated
        self.includesPostMigrationEntry = includesPostMigrationEntry
        self.addsEntryAfterRestore = addsEntryAfterRestore
        self.resolvesNamesAfterRestore = resolvesNamesAfterRestore
        self.stableDeviceID = stableDeviceID
        self.mutationStableDeviceID = mutationStableDeviceID
        self.boundIdentityStableDeviceID = boundIdentityStableDeviceID
        self.boundVolumeUUID = boundVolumeUUID
        self.boundInspectionFails = boundInspectionFails
        self.includesBrewExecutable = includesBrewExecutable
        self.failApply = failApply
        self.failRestore = failRestore
    }

    static let prefixVolumeUUID = UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))

    func inspectBoundHomebrewOwnership() throws -> HomebrewOwnershipInspection {
        if boundInspectionFails {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        let snapshot = try inspectHomebrewOwnership()
        guard let rootIdentity = snapshot.entries.first(where: { $0.path == "/opt/homebrew" })?.stableIdentity else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        return .init(
            snapshot: snapshot,
            prefixIdentity: .init(
                stableIdentity: .init(
                    deviceID: boundIdentityStableDeviceID ?? rootIdentity.deviceID,
                    inode: rootIdentity.inode
                ),
                volumeUUID: boundVolumeUUID
            )
        )
    }

    func inspectHomebrewOwnership() throws -> HomebrewOwnershipSnapshot {
        if let currentOverride { return currentOverride }
        let owner = isMigrated ? "brewmdm" : "installer"
        let group = isMigrated ? "brewmdm" : "staff"
        var entries = BrewMDMInstallState.fixture(createdAccount: true).ownership.entries.map {
            HomebrewOwnershipEntry(
                path: $0.path,
                kind: $0.kind,
                owner: owner,
                group: group,
                ownerID: isMigrated ? 702 : $0.ownerID,
                groupID: isMigrated ? 703 : $0.groupID,
                stableIdentity: $0.stableIdentity.map {
                    .init(deviceID: stableDeviceID, inode: $0.inode)
                }
            )
        }
        if !includesBrewExecutable {
            entries.removeAll { $0.path == "/opt/homebrew/bin/brew" }
        }
        if includesPostMigrationEntry {
            entries.append(.init(
                path: "/opt/homebrew/Cellar/new-formula/1.0/bin/new-formula",
                kind: .regularFile,
                owner: owner,
                group: group,
                ownerID: isMigrated ? 702 : 501,
                groupID: isMigrated ? 703 : 20,
                stableIdentity: .init(deviceID: stableDeviceID, inode: 3)
            ))
        }
        return .init(entries: entries)
    }

    func applyBrewMDMHomebrewOwnership(from _: HomebrewOwnershipSnapshot) throws {
        applyCalls += 1
        isMigrated = true
        currentOverride = nil
        if failApply { throw HomebrewOwnershipMigrationError.applyFailed }
    }

    func applyBrewMDMHomebrewOwnership(
        from snapshot: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity
    ) throws {
        if let mutationStableDeviceID,
           expectedPrefixIdentity.stableIdentity.deviceID != mutationStableDeviceID
        {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        try applyBrewMDMHomebrewOwnership(from: snapshot)
    }

    func restoreHomebrewOwnership(_ snapshot: HomebrewOwnershipSnapshot) throws {
        if failRestore { throw HomebrewOwnershipMigrationError.rollbackFailed }
        restoredSnapshot = snapshot
        isMigrated = false
        var entries = snapshot.entries.map { entry in
            HomebrewOwnershipEntry(
                path: entry.path,
                kind: entry.kind,
                owner: resolvesNamesAfterRestore ? "installer" : entry.owner,
                group: resolvesNamesAfterRestore ? "staff" : entry.group,
                ownerID: entry.ownerID,
                groupID: entry.groupID,
                stableIdentity: entry.stableIdentity
            )
        }
        if addsEntryAfterRestore {
            entries.append(.init(
                path: "/opt/homebrew/Cellar/raced/1.0/bin/raced",
                kind: .regularFile,
                owner: "brewmdm",
                group: "brewmdm",
                ownerID: 702,
                groupID: 703,
                stableIdentity: .init(deviceID: 1, inode: 4)
            ))
        }
        currentOverride = .init(entries: entries)
    }

    func restoreHomebrewOwnership(
        _ snapshot: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity
    ) throws {
        if let mutationStableDeviceID,
           expectedPrefixIdentity.stableIdentity.deviceID != mutationStableDeviceID
        {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        try restoreHomebrewOwnership(snapshot)
    }
}
