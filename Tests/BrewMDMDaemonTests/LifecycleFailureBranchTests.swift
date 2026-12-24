import Darwin
import Foundation
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMHomebrewOwnership
@testable import BrewMDMServiceLifecycle

@Suite("Installer failure boundaries")
struct LifecycleFailureBranchTests {
    @Test("A write error after publication retains the recorded account for retry")
    func replacementAlreadyPublished() throws {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false)
        let volume = try ownership.inspectBoundHomebrewOwnership().prefixIdentity.volumeUUID
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: false, prefixVolumeUUID: volume))
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: FailedStore(published: state)
        )
        #expect(throws: BrewMDMInstallStateError.persistence) { try lifecycle.install() }
        #expect(try state.read().createdAccount)
        #expect(service.rollbackCalls == 0)
        #expect(try service.inspectBrewMDMServiceAccount() == .exact)
        #expect(ownership.applyCalls == 0)
        try BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: state
        ).install()
        #expect(service.createCalls == 1)
        #expect(ownership.applyCalls == 1)
    }

    @Test("An unreadable install record must not be mistaken for first install")
    func unreadableInstallState() throws {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false)
        let shim = ShimFixture()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: FailedStore(published: nil),
            commandPathShim: shim
        )
        #expect(throws: BrewMDMInstallStateError.corrupt) { try lifecycle.install() }
        #expect(service.createCalls == 0)
        #expect(ownership.applyCalls == 0)
        #expect(shim.events.isEmpty)
    }

    private struct FailedStore: BrewMDMInstallStateStoring {
        let published: LifecycleStateStoreFixture?
        func read() throws -> BrewMDMInstallState {
            guard let published else { throw BrewMDMInstallStateError.corrupt }
            return try published.read()
        }
        func write(_ state: BrewMDMInstallState) throws {
            try published?.write(state)
            throw BrewMDMInstallStateError.persistence
        }
        func remove() throws { Issue.record("unexpected removal") }
        func withExclusiveOperation<Result>(_ body: () throws -> Result) throws -> Result { try body() }
    }

    @Test("A prefix arriving during account creation prevents owner preference publication")
    func prefixArrivesDuringPreparation() throws {
        let directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(chmod(directory.path, 0o700) == 0)
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let preparation = BrewMDMHomebrewPreparation(
            serviceSystem: service, stateStore: LifecycleStateStoreFixture(state: nil),
            requireAbsentPrefix: {
                if service.createCalls > 0 { throw BrewMDMHomebrewPreparationError.prefixNotAbsent }
            },
            preference: .init(directory: directory.path, owner: geteuid(), group: getegid())
        )
        #expect(throws: BrewMDMHomebrewPreparationError.prefixNotAbsent) { try preparation.prepareAccount() }
        #expect(service.createCalls == 1)
        #expect(try service.inspectBrewMDMServiceAccount() == .exact)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("A failed custody write cannot strand an unrecorded replacement account")
    func replacementWriteFailure() throws {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false)
        let volume = try ownership.inspectBoundHomebrewOwnership().prefixIdentity.volumeUUID
        let prior = BrewMDMInstallState.fixture(createdAccount: false, prefixVolumeUUID: volume)
        let state = LifecycleStateStoreFixture(state: prior, writeError: .writeState)
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: state
        )
        #expect(throws: LifecycleFixtureError.writeState) { try lifecycle.install() }
        #expect(try state.read() == prior)
        #expect(service.createCalls == 1)
        #expect(service.rollbackCalls == 1)
        #expect(try service.inspectBrewMDMServiceAccount() == .absent)
        #expect(ownership.applyCalls == 0)
    }

    @Test("A failed volume identity upgrade stops before account or prefix changes", arguments: [true, false])
    func volumeUpgradeFailure(install: Bool) throws {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture()
        let prior = BrewMDMInstallState.fixture(createdAccount: true)
        let state = LifecycleStateStoreFixture(state: prior, writeError: .writeState)
        let shim = ShimFixture()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: state, commandPathShim: shim
        )
        #expect(throws: LifecycleFixtureError.writeState) {
            if install { try lifecycle.install() } else { try lifecycle.uninstall() }
        }
        #expect(try state.read() == prior)
        #expect(state.writeCalls == 1)
        #expect(service.createCalls == 0 && service.removalCalls == 0)
        #expect(ownership.applyCalls == 0 && ownership.restoredSnapshot == nil)
        #expect(shim.events.isEmpty)
    }

    @Test("A failed preauthorisation handoff resumes without repeating account creation or migration")
    func installHandoffFailure() throws {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false)
        let state = LifecycleStateStoreFixture(state: nil)
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: state
        )
        #expect(throws: Stop.handoff) { try lifecycle.install { throw Stop.handoff } }
        let committed = try state.read()
        #expect(committed.createdAccount)
        var resumed = false
        try lifecycle.install { resumed = true }
        #expect(resumed)
        #expect(try state.read() == committed)
        #expect(service.createCalls == 1 && service.rollbackCalls == 0)
        #expect(ownership.applyCalls == 1)
    }

    @Test("Uninstall keeps the snapshot until every cleanup step succeeds", arguments: Stop.allCases)
    func interruptedRemoval(at stop: Stop) throws {
        let service = LifecycleServiceSystemFixture()
        let ownership = LifecycleOwnershipSystemFixture(resolvesNamesAfterRestore: true)
        let state = LifecycleStateStoreFixture(state: .fixture(createdAccount: true))
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: state,
            deviceIdentityKeyRemover: stop, endpointLogStatusArtifactRemover: stop
        )
        #expect(throws: stop) {
            try lifecycle.uninstall { if stop == .handoff { throw Stop.handoff } }
        }
        #expect(!state.isAbsent)
        #expect(service.removalCalls == (stop == .key ? 1 : 0))
        #expect(ownership.restoredSnapshot != nil)
        try BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: state
        ).uninstall()
        #expect(state.isAbsent)
        #expect(try service.inspectBrewMDMServiceAccount() == .absent)
    }

    enum Stop: Error, CaseIterable, BrewMDMDeviceIdentityKeyRemoving, BrewMDMEndpointLogStatusArtifactRemoving {
        case status, handoff, key

        func removeEndpointLogStatusArtifacts() throws {
            if self == .status { throw self }
        }

        func removeDeviceIdentityKeyIfPresent() throws {
            if self == .key { throw self }
        }
    }
}
