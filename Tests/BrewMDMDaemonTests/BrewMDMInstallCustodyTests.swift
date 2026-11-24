import Foundation
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMHomebrewOwnership
@testable import BrewMDMServiceLifecycle

@Suite("BrewMDM installer account custody")
struct BrewMDMInstallCustodyTests {
    @Test("late install failures restore custody for recovered and freshly created accounts", arguments: [false, true], [false, true])
    func lateFailureRestoresOnlyThisAttemptChanges(recovering: Bool, failMigration: Bool) throws {
        let before: BrewMDMServiceAccountState = recovering ? .interruptedCreation : .absent
        let service = LifecycleServiceSystemFixture(initialState: before)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false, failApply: failMigration)
        let original = try ownership.inspectHomebrewOwnership()
        let state = LifecycleStateStoreFixture(state: nil, writeError: failMigration ? nil : .writeState)
        let shim = ShimFixture()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service, ownershipSystem: ownership, stateStore: state, commandPathShim: shim
        )

        if failMigration {
            #expect(throws: HomebrewOwnershipMigrationError.applyFailed) { try lifecycle.install() }
        } else {
            #expect(throws: LifecycleFixtureError.writeState) { try lifecycle.install() }
        }
        #expect(try service.inspectBrewMDMServiceAccount() == before)
        #expect(service.createCalls == 1 && service.removalCalls == 0)
        #expect(try ownership.inspectHomebrewOwnership() == original)
        #expect(state.isAbsent && state.writeCalls == (failMigration ? 0 : 1))
        #expect(shim.events.isEmpty)
    }

    @Test("failed ownership rollback preserves the exact freshly created account", arguments: [false, true])
    func failedOwnershipRollbackDoesNotUndoAccount(failMigration: Bool) throws {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(
            initiallyMigrated: false, failApply: failMigration, failRestore: true
        )
        let state = LifecycleStateStoreFixture(state: nil, writeError: failMigration ? nil : .writeState)
        let lifecycle = BrewMDMInstallLifecycle(serviceSystem: service, ownershipSystem: ownership, stateStore: state)

        if failMigration {
            #expect(throws: HomebrewOwnershipMigrationError.rollbackFailed) { try lifecycle.install() }
        } else {
            #expect(throws: BrewMDMInstallRollbackFailure.self) { try lifecycle.install() }
        }
        #expect(try service.inspectBrewMDMServiceAccount() == .exact)
        #expect(ownership.isMigrated && state.isAbsent)
    }

    @Test("successful recovery grants no new uninstall custody", arguments: [nil, false, true] as [Bool?])
    func successfulRecoveryDoesNotClaimCustody(previousCustody: Bool?) throws {
        let service = LifecycleServiceSystemFixture(initialState: .interruptedCreation)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false)
        let state = LifecycleStateStoreFixture(state: previousCustody.map { .fixture(createdAccount: $0) })
        let lifecycle = BrewMDMInstallLifecycle(serviceSystem: service, ownershipSystem: ownership, stateStore: state)

        try lifecycle.install()

        #expect(try service.inspectBrewMDMServiceAccount() == .exact)
        #expect(try state.read().createdAccount == (previousCustody ?? false))
        #expect(ownership.isMigrated)
    }

    @Test("recorded install restores interrupted home custody after a failed migration")
    func recordedRecoveryWithFailedMigrationRestoresAccount() throws {
        let service = LifecycleServiceSystemFixture(initialState: .interruptedCreation)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false, failApply: true)
        let original = BrewMDMInstallState.fixture(
            createdAccount: false, prefixVolumeUUID: LifecycleOwnershipSystemFixture.prefixVolumeUUID
        )
        let state = LifecycleStateStoreFixture(state: original)
        let lifecycle = BrewMDMInstallLifecycle(serviceSystem: service, ownershipSystem: ownership, stateStore: state)

        #expect(throws: HomebrewOwnershipMigrationError.applyFailed) { try lifecycle.install() }
        #expect(try service.inspectBrewMDMServiceAccount() == .interruptedCreation)
        #expect(try state.read() == original)
        #expect(state.writeCalls == 0)
    }
}

final class LifecycleStateStoreFixture: BrewMDMInstallStateStoring, @unchecked Sendable {
    private var state: BrewMDMInstallState?
    private let writeError: LifecycleFixtureError?
    var isAbsent: Bool { state == nil }
    private(set) var writeCalls = 0

    init(state: BrewMDMInstallState?, writeError: LifecycleFixtureError? = nil) {
        self.state = state
        self.writeError = writeError
    }

    func read() throws -> BrewMDMInstallState {
        guard let state else { throw BrewMDMInstallStateError.absent }
        return state
    }

    func write(_ state: BrewMDMInstallState) throws {
        writeCalls += 1
        if let writeError { throw writeError }
        self.state = state
    }
    func remove() throws { state = nil }
    func withExclusiveOperation<Result>(_ body: () throws -> Result) throws -> Result { try body() }
}

extension BrewMDMInstallState {
    static func fixture(
        createdAccount: Bool,
        ownerID: UInt32 = 501,
        groupID: UInt32 = 20,
        prefixVolumeUUID: UUID? = nil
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
            ]),
            prefixVolumeUUID: prefixVolumeUUID
        )
    }
}
