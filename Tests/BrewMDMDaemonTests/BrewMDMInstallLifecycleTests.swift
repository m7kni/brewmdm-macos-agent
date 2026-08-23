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
                current: current
            )
        }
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

    @Test("shim reconciliation activates last and deactivates collisions")
    func shimReconciliationOrdersActivationLast() throws {
        let availableFiles = ShimFileSystemFixture()
        #expect(try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .absent),
            files: availableFiles
        ).reconcile() == .available)
        #expect(availableFiles.events == ["validate", "launcher", "marker:available", "runtime-directory", "activate"])

        let collisionFiles = ShimFileSystemFixture()
        #expect(try BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .externalManagerPresent),
            files: collisionFiles
        ).reconcile() == .externalManagerPresent)
        #expect(collisionFiles.events == ["deactivate", "marker:external-manager-present"])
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
        #expect(try unavailable.collision() == .unavailable)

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
        #expect(try fixture.mode("private/var/run/brewmdm") == 0o771)
        #expect(try fixture.owner("private/var/run/brewmdm") == getuid())
        #expect(try fixture.group("private/var/run/brewmdm") == getgid())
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

    @Test("optional shim failure cannot roll back the committed core install")
    func shimFailureLeavesCoreInstallCommitted() throws {
        let state = LifecycleStateStoreFixture(state: nil)
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false)

        #expect(throws: LifecycleFixtureError.shim) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state,
                commandPathShim: FailingShimFixture()
            ).install()
        }

        #expect(!state.isAbsent)
        #expect(try state.read().createdAccount)
        #expect(try service.inspectBrewMDMServiceAccount() == .exact)
        #expect(service.removalCalls == 0)
        #expect(ownership.isMigrated)
        #expect(ownership.restoredSnapshot == nil)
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
        #expect(try fixture.mode("private/var/run/brewmdm") == 0o771)
        #expect(try fixture.owner("private/var/run/brewmdm") == getuid())
        #expect(try fixture.group("private/var/run/brewmdm") == getgid())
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
        let files = try DarwinBrewCommandPathShimFileSystem(runtimeGroupID: getgid())

        // Asserts the parent walk alone. Reading this through
        // `userOriginStatus()` would conflate it with the state of the shim
        // assets, so the test could pass or fail for reasons unrelated to the
        // invariant -- the same blindness the injected-root fixtures have.
        try files.validateInstallPathParents()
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
            probe: ShimProbeFixture(collision: .unavailable),
            files: files
        )

        #expect(try shim.reconcile() == .collisionCheckUnavailable)
        #expect(files.events == ["deactivate", "marker-attempted"])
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
        #expect(files.events == ["deactivate-failed", "marker:external-manager-present"])
    }

    @Test("an external manager whose marker write fails does not throw")
    func externalManagerSurvivesAFailedMarkerWrite() throws {
        let files = MarkerFailingShimFileSystemFixture()
        let shim = BrewCommandPathShimLifecycle(
            probe: ShimProbeFixture(collision: .externalManagerPresent),
            files: files
        )

        #expect(try shim.reconcile() == .collisionCheckUnavailable)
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
    func reconcileHandoffRuntimeDirectory() throws {}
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
    func reconcileHandoffRuntimeDirectory() throws {}
    func atomicallyActivatePath(_: Data) throws {}
    func uninstallToForwardingTombstone() throws {}
}

private final class ShimFixture: BrewCommandPathShimReconciling, @unchecked Sendable {
    var events: [String] = []
    func reconcile() throws -> BrewCommandPathShimStatus { events.append("reconcile"); return .available }
    func uninstallToTombstone() throws { events.append("tombstone") }
}

private struct FailingShimFixture: BrewCommandPathShimReconciling {
    func reconcile() throws -> BrewCommandPathShimStatus { throw LifecycleFixtureError.shim }
    func uninstallToTombstone() throws {}
}

private struct ShimProbeFixture: BrewCommandPathShimProbe {
    let result: BrewCommandPathShimCollision
    init(collision: BrewCommandPathShimCollision) { result = collision }
    func collision() throws -> BrewCommandPathShimCollision { result }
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
    func reconcileHandoffRuntimeDirectory() throws { events.append("runtime-directory") }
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

private final class ShimRootFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("brewmdm-shim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for relative in [
            "Library",
            "Library/Application Support",
            "Library/Application Support/BrewMDM",
            "private",
            "private/etc",
            "private/etc/paths.d",
            "private/var",
            "private/var/run",
        ] {
            let url = root.appendingPathComponent(relative, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            guard chmod(url.path, 0o755) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func fileSystem() throws -> DarwinBrewCommandPathShimFileSystem {
        try DarwinBrewCommandPathShimFileSystem(
            root: root,
            expectedUserID: getuid(),
            expectedGroupID: getgid(),
            runtimeGroupID: getgid()
        )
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

private enum LifecycleFixtureError: Error {
    case removeAccount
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

private final class LifecycleServiceSystemFixture: BrewMDMServiceAccountSystem, @unchecked Sendable {
    var removalError: LifecycleFixtureError?
    private let stateAfterRemovalFailure: BrewMDMServiceAccountState?
    private var state: BrewMDMServiceAccountState
    private(set) var createCalls = 0
    private(set) var removalCalls = 0

    init(
        initialState: BrewMDMServiceAccountState = .exact,
        removalError: LifecycleFixtureError? = nil,
        stateAfterRemovalFailure: BrewMDMServiceAccountState? = nil
    ) {
        state = initialState
        self.removalError = removalError
        self.stateAfterRemovalFailure = stateAfterRemovalFailure
    }

    func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState { state }

    func createBrewMDMServiceAccount() throws {
        createCalls += 1
        state = .exact
    }

    func removeBrewMDMServiceAccountIfExact() throws {
        removalCalls += 1
        if let removalError {
            if let stateAfterRemovalFailure { state = stateAfterRemovalFailure }
            throw removalError
        }
        state = .absent
    }
}

private final class LifecycleOwnershipSystemFixture: HomebrewOwnershipMigrationSystem, @unchecked Sendable {
    private(set) var isMigrated = true
    private(set) var applyCalls = 0
    private(set) var restoredSnapshot: HomebrewOwnershipSnapshot?
    private let includesPostMigrationEntry: Bool
    private let addsEntryAfterRestore: Bool
    private let resolvesNamesAfterRestore: Bool
    private var currentOverride: HomebrewOwnershipSnapshot?

    init(
        initiallyMigrated: Bool = true,
        includesPostMigrationEntry: Bool = false,
        addsEntryAfterRestore: Bool = false,
        resolvesNamesAfterRestore: Bool = false
    ) {
        isMigrated = initiallyMigrated
        self.includesPostMigrationEntry = includesPostMigrationEntry
        self.addsEntryAfterRestore = addsEntryAfterRestore
        self.resolvesNamesAfterRestore = resolvesNamesAfterRestore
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
                stableIdentity: $0.stableIdentity
            )
        }
        if includesPostMigrationEntry {
            entries.append(.init(
                path: "/opt/homebrew/Cellar/new-formula/1.0/bin/new-formula",
                kind: .regularFile,
                owner: owner,
                group: group,
                ownerID: isMigrated ? 702 : 501,
                groupID: isMigrated ? 703 : 20,
                stableIdentity: .init(deviceID: 1, inode: 3)
            ))
        }
        return .init(entries: entries)
    }

    func applyBrewMDMHomebrewOwnership(from _: HomebrewOwnershipSnapshot) throws {
        applyCalls += 1
        isMigrated = true
        currentOverride = nil
    }

    func restoreHomebrewOwnership(_ snapshot: HomebrewOwnershipSnapshot) throws {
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
}

private final class LifecycleStateStoreFixture: BrewMDMInstallStateStoring, @unchecked Sendable {
    private var state: BrewMDMInstallState?
    var isAbsent: Bool { state == nil }

    init(state: BrewMDMInstallState?) { self.state = state }

    func read() throws -> BrewMDMInstallState {
        guard let state else { throw BrewMDMInstallStateError.absent }
        return state
    }

    func write(_ state: BrewMDMInstallState) throws { self.state = state }
    func remove() throws { state = nil }
    func withExclusiveOperation<Result>(_ body: () throws -> Result) throws -> Result { try body() }
}

private extension BrewMDMInstallState {
    static func fixture(
        createdAccount: Bool,
        ownerID: UInt32 = 501,
        groupID: UInt32 = 20
    ) -> Self {
        .init(
            createdAccount: createdAccount,
            ownership: .init(entries: [
                .init(
                    path: "/opt/homebrew",
                    kind: .directory,
                    owner: "",
                    group: "",
                    ownerID: ownerID,
                    groupID: groupID,
                    stableIdentity: .init(deviceID: 1, inode: 1)
                ),
                .init(
                    path: "/opt/homebrew/bin/brew",
                    kind: .regularFile,
                    owner: "",
                    group: "",
                    ownerID: ownerID,
                    groupID: groupID,
                    stableIdentity: .init(deviceID: 1, inode: 2)
                ),
            ])
        )
    }
}
