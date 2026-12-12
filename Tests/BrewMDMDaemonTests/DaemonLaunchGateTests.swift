import Darwin
import Dispatch
import Foundation
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMHomebrewOwnership
@testable import BrewMDMServiceLifecycle
@testable import BrewMDMXPC

@Suite("BrewMDM daemon launch gate")
struct DaemonLaunchGateTests {
    @Test("only the fixed non-root service identity can host the daemon")
    func allowsOnlyServiceIdentity() {
        #expect(
            BrewMDMDaemonLaunchGate.validate(effectiveUserID: 501, accountName: "brewmdm")
                == .allowed
        )
        #expect(
            BrewMDMDaemonLaunchGate.validate(effectiveUserID: 0, accountName: "brewmdm")
                == .rootRejected
        )
        #expect(
            BrewMDMDaemonLaunchGate.validate(effectiveUserID: 501, accountName: "admin")
                == .identityRejected
        )
    }

    @Test("daemon status derives exactly the fixed CLI and app identities from its own Team ID")
    func daemonStatusLaunchConfigurationIsFixed() throws {
        let configuration = try BrewMDMDaemonStatusLaunchConfiguration.make(
            signingInfo: DaemonSigningInfoFixture(.init(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: BrewMDMExecutableContract.daemonBundleIdentifier
            ))
        )

        #expect(configuration.machServiceName.rawValue == BrewMDMDaemonStatusContract.machServiceName)
        #expect(configuration.clientIdentities.bundleIdentifiers == [
            BrewMDMExecutableContract.cliBundleIdentifier,
            BrewMDMExecutableContract.appBundleIdentifier,
        ])
        #expect(
            configuration.clientIdentities.designatedRequirement
                == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\" and (identifier \"\(BrewMDMExecutableContract.cliBundleIdentifier)\" or identifier \"\(BrewMDMExecutableContract.appBundleIdentifier)\")"
        )
        #expect(
            configuration.mutationClientIdentity.bundleIdentifier
                == BrewMDMExecutableContract.appBundleIdentifier
        )
        #expect(
            configuration.mutationClientIdentity.designatedRequirement
                == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\" and identifier \"\(BrewMDMExecutableContract.appBundleIdentifier)\""
        )
        // Only the signed CLI forwards a local user's brew command (macos-agent #440).
        #expect(
            configuration.localHomebrewClientIdentity.designatedRequirement
                == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\" and identifier \"\(BrewMDMExecutableContract.cliBundleIdentifier)\""
        )
        #expect(
            configuration.policyRefreshConfiguration.machServiceName.rawValue
                == BrewMDMDaemonPolicyRefreshContract.machServiceName
        )
        #expect(
            configuration.policyRefreshConfiguration.clientIdentity.bundleIdentifier
                == String(BrewMDMExecutableContract.daemonBundleIdentifier.dropLast(".daemon".count))
                    + ".containment"
        )
        #expect(throws: BrewMDMDaemonStatusLaunchError.unexpectedSelfIdentifier) {
            try BrewMDMDaemonStatusLaunchConfiguration.make(
                signingInfo: DaemonSigningInfoFixture(.init(
                    teamIdentifier: "ABCDE12345",
                    bundleIdentifier: BrewMDMExecutableContract.daemonBundleIdentifier + ".unexpected"
                ))
            )
        }
    }

    @Test("the installation lifecycle has only fixed subcommands")
    func lifecycleCommandIsClosed() {
        #expect(BrewMDMInstallLifecycleCommand.parse(["install"]) == .install)
        #expect(BrewMDMInstallLifecycleCommand.parse(["uninstall"]) == .uninstall)
        #expect(BrewMDMInstallLifecycleCommand.parse([]) == nil)
        #expect(BrewMDMInstallLifecycleCommand.parse(["install", "--path", "/tmp"]) == nil)
    }

    @Test("installation creates the fixed account before the fixed-prefix migration")
    func installationComposesClosedLifecyclesInOrder() throws {
        let events = LifecycleEvents()
        let service = ServiceSystemFixture(events: events)
        let ownership = OwnershipSystemFixture(events: events)
        let state = InstallStateFixture(events: events)

        try BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        ).install()

        #expect(events.values == ["read-state", "create-account", "migrate-homebrew", "write-state"])
    }

    @Test("installation recreates the fixed identity before resolving orphaned managed ownership")
    func installationRecoversOrphanedManagedOwnershipAfterAccountRecreation() throws {
        let events = LifecycleEvents()
        let service = ServiceSystemFixture(events: events)
        let ownership = OrphanedManagedOwnershipFixture(serviceAccountIsExact: {
            service.isExact
        })
        let state = InstallStateFixture(events: events)

        try BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        ).install()

        #expect(events.values == ["read-state", "create-account", "write-state"])
        #expect(ownership.applyCalls == 0)
    }

    @Test("an account lifecycle failure prevents any ownership operation")
    func accountFailurePreventsOwnershipMigration() {
        let events = LifecycleEvents()
        let service = ServiceSystemFixture(events: events, state: .conflicting)
        let ownership = OwnershipSystemFixture(events: events)
        let state = InstallStateFixture(events: events)

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state
            ).install()
        }
        #expect(events.values == ["read-state"])
    }

    @Test("a migration failure removes only the newly created exact account")
    func migrationFailureRollsBackNewAccount() {
        let events = LifecycleEvents()
        let service = ServiceSystemFixture(events: events)
        let ownership = OwnershipSystemFixture(events: events, applyFails: true)
        let state = InstallStateFixture(events: events)

        #expect(throws: HomebrewOwnershipMigrationError.applyFailed) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state
            ).install()
        }
        #expect(events.values == [
            "read-state", "create-account", "migrate-homebrew", "restore-homebrew", "remove-account",
        ])
    }

    @Test("a failed migration restore retains the created account and propagates the restore failure")
    func failedInstallRestoreStopsBeforeAccountRemoval() {
        let events = LifecycleEvents()
        let service = ServiceSystemFixture(events: events)
        let ownership = OwnershipSystemFixture(events: events, applyFails: true, restoreFails: true)
        let state = InstallStateFixture(events: events)

        #expect(throws: HomebrewOwnershipMigrationError.rollbackFailed) {
            try BrewMDMInstallLifecycle(
                serviceSystem: service,
                ownershipSystem: ownership,
                stateStore: state
            ).install()
        }

        #expect(service.removalCount == 0)
        #expect(events.values == [
            "read-state", "create-account", "migrate-homebrew", "restore-homebrew",
        ])
    }

    @Test("a recorded install is idempotent and uninstall restores before removing its account")
    func installUninstallProvenance() throws {
        let events = LifecycleEvents(); let service = ServiceSystemFixture(events: events)
        let ownership = OwnershipSystemFixture(events: events); let state = InstallStateFixture(events: events)
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        )
        try lifecycle.install(); try lifecycle.install(); try lifecycle.uninstall()
        #expect(events.values == [
            "read-state",
            "create-account",
            "migrate-homebrew",
            "write-state",
            "read-state",
            "read-state",
            "restore-homebrew",
            "remove-account",
            "remove-state",
        ])
        #expect(state.isAbsent)
    }

    @Test("a failed ownership restore leaves installer provenance and its created account intact")
    func failedRestoreStopsUninstallBeforeAccountOrStateRemoval() throws {
        let events = LifecycleEvents()
        let service = ServiceSystemFixture(events: events)
        let ownership = OwnershipSystemFixture(events: events, restoreFails: true)
        let state = InstallStateFixture(events: events)
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        )

        try lifecycle.install()
        #expect(throws: FixtureError.restore) { try lifecycle.uninstall() }

        #expect(service.removalCount == 0)
        #expect(!state.isAbsent)
        #expect(events.values == [
            "read-state", "create-account", "migrate-homebrew", "write-state",
            "read-state", "restore-homebrew",
        ])
    }

    @Test("the complete lifecycle is held under one exclusive installer operation")
    func lifecycleUsesOneExclusiveOperation() throws {
        let events = LifecycleEvents()
        let service = ServiceSystemFixture(events: events)
        let ownership = OwnershipSystemFixture(events: events)
        let state = InstallStateFixture(events: events, recordLocks: true)

        try BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state
        ).install()

        #expect(events.values == [
            "lock-state",
            "read-state",
            "create-account",
            "migrate-homebrew",
            "write-state",
            "unlock-state",
        ])
    }

    @Test("a lifecycle waits for the fixed installer lock before inspecting or mutating")
    func lifecycleSerializesAcrossStoreInstances() throws {
        let directory = try LockedStateDirectoryFixture()
        let holderStore = directory.store()
        let lifecycleStore = directory.store()
        let events = LifecycleEvents()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: ServiceSystemFixture(events: events),
            ownershipSystem: OwnershipSystemFixture(events: events),
            stateStore: lifecycleStore
        )
        let gate = LifecycleOperationGate()

        DispatchQueue.global().async {
            try? holderStore.withExclusiveOperation {
                gate.lockHeld.signal()
                _ = gate.releaseLock.wait(timeout: .distantFuture)
            }
        }
        #expect(gate.lockHeld.wait(timeout: .now() + 1) == .success)
        DispatchQueue.global().async {
            try? lifecycle.install()
            gate.completed.signal()
        }
        #expect(gate.completed.wait(timeout: .now()) == .timedOut)
        #expect(events.values.isEmpty)

        gate.releaseLock.signal()
        #expect(gate.completed.wait(timeout: .now() + 1) == .success)
        #expect(events.values == ["create-account", "migrate-homebrew"])
    }
}

private struct DaemonSigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    let value: BrewMDMSelfSigningInfo
    init(_ value: BrewMDMSelfSigningInfo) { self.value = value }
    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo { value }
}

private final class LifecycleEvents: @unchecked Sendable {
    var values: [String] = []
}

private final class ServiceSystemFixture: BrewMDMServiceAccountSystem, @unchecked Sendable {
    private let events: LifecycleEvents
    private var state: BrewMDMServiceAccountState
    private(set) var removalCount = 0

    init(events: LifecycleEvents, state: BrewMDMServiceAccountState = .absent) {
        self.events = events
        self.state = state
    }

    func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState {
        state
    }

    func createBrewMDMServiceAccount() throws -> BrewMDMServiceAccountCreationReceipt {
        events.values.append("create-account")
        state = .exact
        return .fresh { try self.removeBrewMDMServiceAccountIfExact() }
    }

    func removeBrewMDMServiceAccountIfExact() throws {
        events.values.append("remove-account")
        removalCount += 1
        state = .absent
    }

    var isExact: Bool { state == .exact }
}

/// Models the post-wipe state where the fixed Homebrew tree is still owned by
/// the former BrewMDM UID/GID. The bound pre-account inspection preserves the
/// numeric provenance while name resolution follows account recreation.
private final class OrphanedManagedOwnershipFixture: HomebrewOwnershipMigrationSystem, @unchecked Sendable {
    private let serviceAccountIsExact: @Sendable () -> Bool
    private(set) var applyCalls = 0

    init(serviceAccountIsExact: @escaping @Sendable () -> Bool) {
        self.serviceAccountIsExact = serviceAccountIsExact
    }

    func inspectHomebrewOwnership() throws -> HomebrewOwnershipSnapshot {
        let owner = serviceAccountIsExact() ? "brewmdm" : ""
        return HomebrewOwnershipSnapshot(entries: [
            .init(
                path: "/opt/homebrew",
                kind: .directory,
                owner: owner,
                group: owner,
                ownerID: 502,
                groupID: 502,
                stableIdentity: .init(deviceID: 1, inode: 1)
            ),
            .init(
                path: "/opt/homebrew/bin/brew",
                kind: .regularFile,
                owner: owner,
                group: owner,
                ownerID: 502,
                groupID: 502,
                stableIdentity: .init(deviceID: 1, inode: 2)
            ),
        ])
    }

    func inspectBoundHomebrewOwnership() throws -> HomebrewOwnershipInspection {
        let snapshot = try inspectHomebrewOwnership()
        return .init(
            snapshot: snapshot,
            prefixIdentity: .init(
                stableIdentity: .init(deviceID: 1, inode: 1),
                volumeUUID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
            )
        )
    }

    func applyBrewMDMHomebrewOwnership(from snapshot: HomebrewOwnershipSnapshot) throws {
        applyCalls += 1
    }

    func restoreHomebrewOwnership(_ snapshot: HomebrewOwnershipSnapshot) throws {}
}

private final class OwnershipSystemFixture: HomebrewOwnershipMigrationSystem, @unchecked Sendable {
    private let events: LifecycleEvents
    private var migrated = false
    private let applyFails: Bool
    private let restoreFails: Bool

    init(events: LifecycleEvents, applyFails: Bool = false, restoreFails: Bool = false) {
        self.events = events
        self.applyFails = applyFails
        self.restoreFails = restoreFails
    }

    func inspectHomebrewOwnership() throws -> HomebrewOwnershipSnapshot {
        let owner = migrated ? "brewmdm" : "installer"
        let group = migrated ? "brewmdm" : "staff"
        return HomebrewOwnershipSnapshot(entries: [
            .init(
                path: "/opt/homebrew",
                kind: .directory,
                owner: owner,
                group: group,
                ownerID: UInt32(geteuid()),
                groupID: UInt32(getegid()),
                stableIdentity: .init(deviceID: 1, inode: 1)
            ),
            .init(
                path: "/opt/homebrew/bin/brew",
                kind: .regularFile,
                owner: owner,
                group: group,
                ownerID: UInt32(geteuid()),
                groupID: UInt32(getegid()),
                stableIdentity: .init(deviceID: 1, inode: 2)
            ),
        ])
    }

    func inspectBoundHomebrewOwnership() throws -> HomebrewOwnershipInspection {
        .init(
            snapshot: try inspectHomebrewOwnership(),
            prefixIdentity: .init(
                stableIdentity: .init(deviceID: 1, inode: 1),
                volumeUUID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
            )
        )
    }

    func applyBrewMDMHomebrewOwnership(from snapshot: HomebrewOwnershipSnapshot) throws {
        events.values.append("migrate-homebrew")
        if applyFails { throw FixtureError.apply }
        migrated = true
    }

    func restoreHomebrewOwnership(_ snapshot: HomebrewOwnershipSnapshot) throws {
        events.values.append("restore-homebrew")
        if restoreFails { throw FixtureError.restore }
        migrated = false
    }
}

private enum FixtureError: Error {
    case apply
    case restore
}

private final class InstallStateFixture: BrewMDMInstallStateStoring, @unchecked Sendable {
    private let events: LifecycleEvents
    private let recordLocks: Bool
    private var state: BrewMDMInstallState?

    init(events: LifecycleEvents, recordLocks: Bool = false) {
        self.events = events
        self.recordLocks = recordLocks
    }

    func read() throws -> BrewMDMInstallState {
        events.values.append("read-state")
        guard let state else { throw BrewMDMInstallStateError.absent }
        return state
    }

    func write(_ state: BrewMDMInstallState) throws {
        events.values.append("write-state")
        self.state = state
    }

    func remove() throws {
        events.values.append("remove-state")
        state = nil
    }

    func withExclusiveOperation<Result>(_ body: () throws -> Result) throws -> Result {
        if recordLocks { events.values.append("lock-state") }
        defer {
            if recordLocks { events.values.append("unlock-state") }
        }
        return try body()
    }
    var isAbsent: Bool { state == nil }
}

private final class LifecycleOperationGate: @unchecked Sendable {
    let lockHeld = DispatchSemaphore(value: 0)
    let releaseLock = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
}

private final class LockedStateDirectoryFixture {
    private let directory: URL

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-lifecycle-lock-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, S_IRWXU) == 0
        else { throw POSIXError(.EPERM) }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func store() -> DarwinBrewMDMInstallStateStore {
        DarwinBrewMDMInstallStateStore(testDirectory: directory.path)
    }
}
