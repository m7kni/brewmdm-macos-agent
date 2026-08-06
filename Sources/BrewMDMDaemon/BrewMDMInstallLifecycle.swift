import BrewMDMHomebrewOwnership
import BrewMDMServiceLifecycle

/// Composition root for the two fixed installation operations.
///
/// No path, account, group, command, or argv enters this type. The account
/// lifecycle must reach an independently read-back exact state before the
/// descriptor-relative Homebrew migration is allowed to start.
package struct BrewMDMInstallLifecycle: Sendable {
    private let serviceSystem: any BrewMDMServiceAccountSystem
    private let ownershipSystem: any HomebrewOwnershipMigrationSystem
    private let stateStore: any BrewMDMInstallStateStoring

    package init(
        serviceSystem: any BrewMDMServiceAccountSystem,
        ownershipSystem: any HomebrewOwnershipMigrationSystem,
        stateStore: any BrewMDMInstallStateStoring
    ) {
        self.serviceSystem = serviceSystem
        self.ownershipSystem = ownershipSystem
        self.stateStore = stateStore
    }

    package func install() throws {
        try stateStore.withExclusiveOperation {
            try installLocked()
        }
    }

    package func uninstall() throws {
        try stateStore.withExclusiveOperation {
            try uninstallLocked()
        }
    }

    private func installLocked() throws {
        do {
            _ = try stateStore.read()
            return
        } catch BrewMDMInstallStateError.absent {}
        let accountOutcome = try BrewMDMServiceAccountLifecycle(system: serviceSystem).ensure()
        let originalOwnership: HomebrewOwnershipSnapshot
        do {
            originalOwnership = try ownershipSystem.inspectHomebrewOwnership()
        } catch {
            if accountOutcome == .created {
                try serviceSystem.removeBrewMDMServiceAccountIfExact()
            }
            throw error
        }
        do {
            _ = try HomebrewOwnershipMigration(system: ownershipSystem).migrate()
            try stateStore.write(.init(createdAccount: accountOutcome == .created, ownership: originalOwnership))
        } catch {
            try ownershipSystem.restoreHomebrewOwnership(originalOwnership)
            if accountOutcome == .created {
                try serviceSystem.removeBrewMDMServiceAccountIfExact()
            }
            throw error
        }
    }

    private func uninstallLocked() throws {
        let state = try stateStore.read()
        try ownershipSystem.restoreHomebrewOwnership(state.ownership)
        if state.createdAccount {
            try serviceSystem.removeBrewMDMServiceAccountIfExact()
        }
        try stateStore.remove()
    }
}
