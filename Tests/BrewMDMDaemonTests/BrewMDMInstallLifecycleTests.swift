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
}

private enum LifecycleFixtureError: Error {
    case removeAccount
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
        includesPostMigrationEntry: Bool = false,
        addsEntryAfterRestore: Bool = false,
        resolvesNamesAfterRestore: Bool = false
    ) {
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
