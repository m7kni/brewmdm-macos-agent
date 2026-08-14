import BrewMDMBuild
import BrewMDMHomebrewOwnership
import BrewMDMServiceLifecycle
import Foundation
import Security

package enum BrewMDMInstallLifecycleStage: String, Equatable, Sendable {
    case admission
    case serviceAccountComposition = "service-account-composition"
    case operationLock = "operation-lock"
    case stateRead = "state-read"
    case serviceAccountInspection = "service-account-inspection"
    case serviceAccountEnsure = "service-account-ensure"
    case homebrewOwnershipInspection = "homebrew-ownership-inspection"
    case homebrewOwnershipMigration = "homebrew-ownership-migration"
    case homebrewOwnershipRestorationPlanning = "homebrew-ownership-restoration-planning"
    case homebrewOwnershipRestoration = "homebrew-ownership-restoration"
    case homebrewOwnershipRestorationReadback = "homebrew-ownership-restoration-readback"
    case installRollback = "install-rollback"
    case serviceAccountRemoval = "service-account-removal"
    case deviceIdentityKeyRemoval = "device-identity-key-removal"
    case stateWrite = "state-write"
    case stateRemoval = "state-removal"
}

package protocol BrewMDMDeviceIdentityKeyRemoving: Sendable {
    func removeDeviceIdentityKeyIfPresent() throws
}

package struct BrewMDMSystemKeychainDeviceIdentityKeyRemovalQuery: Equatable, Sendable {
    package static let applicationTag =
        "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).root-helper.device-identity.v1"
    package static let systemKeychainPath = "/Library/Keychains/System.keychain"

    package let applicationTag: String
    package let systemKeychainPath: String

    package init(
        applicationTag: String = Self.applicationTag,
        systemKeychainPath: String = Self.systemKeychainPath
    ) {
        self.applicationTag = applicationTag
        self.systemKeychainPath = systemKeychainPath
    }
}

package enum BrewMDMSystemKeychainDeviceIdentityKeyRemoval {
    package static func remove<Keychain>(
        query: BrewMDMSystemKeychainDeviceIdentityKeyRemovalQuery = .init(),
        openKeychain: (String) throws -> Keychain,
        delete: (Keychain, Data) throws -> OSStatus
    ) throws {
        let keychain = try openKeychain(query.systemKeychainPath)
        let status = try delete(keychain, Data(query.applicationTag.utf8))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BrewMDMSystemKeychainDeviceIdentityKeyRemovalError.deletionFailed(status)
        }
    }
}

package enum BrewMDMSystemKeychainDeviceIdentityKeyRemovalError: Error, Equatable, Sendable {
    case deletionFailed(OSStatus)
}

package final class DarwinBrewMDMSystemKeychainDeviceIdentityKeyRemover:
    BrewMDMDeviceIdentityKeyRemoving,
    @unchecked Sendable
{
    package init() {}

    package func removeDeviceIdentityKeyIfPresent() throws {
        try BrewMDMSystemKeychainDeviceIdentityKeyRemoval.remove(
            openKeychain: { path in
                var keychain: SecKeychain?
                guard SecKeychainOpen(path, &keychain) == errSecSuccess,
                      let keychain
                else {
                    throw BrewMDMSystemKeychainDeviceIdentityKeyRemovalError.deletionFailed(
                        errSecNoSuchKeychain
                    )
                }
                return keychain
            },
            delete: { keychain, applicationTag in
                let query: [CFString: Any] = [
                    kSecClass: kSecClassKey,
                    kSecAttrApplicationTag: applicationTag,
                    kSecMatchSearchList: [keychain] as CFArray,
                ]
                return SecItemDelete(query as CFDictionary)
            }
        )
    }
}

package protocol BrewMDMInstallLifecycleStageRecording: Sendable {
    func record(_ stage: BrewMDMInstallLifecycleStage)
}

package final class BrewMDMInstallLifecycleStageRecorder:
    BrewMDMInstallLifecycleStageRecording,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storedStage: BrewMDMInstallLifecycleStage

    package init(initialStage: BrewMDMInstallLifecycleStage = .admission) {
        storedStage = initialStage
    }

    package var stage: BrewMDMInstallLifecycleStage {
        lock.withLock { storedStage }
    }

    package func record(_ stage: BrewMDMInstallLifecycleStage) {
        lock.withLock { storedStage = stage }
    }
}

private struct BrewMDMDiscardingInstallLifecycleStageRecorder:
    BrewMDMInstallLifecycleStageRecording,
    Sendable
{
    func record(_: BrewMDMInstallLifecycleStage) {}
}

private struct BrewMDMDiscardingDeviceIdentityKeyRemover:
    BrewMDMDeviceIdentityKeyRemoving,
    Sendable
{
    func removeDeviceIdentityKeyIfPresent() throws {}
}

package enum BrewMDMHomebrewOwnershipRestorationPlanError: Error, Equatable, Sendable {
    case unsafeSnapshot
}

/// Produces the complete uninstall ownership target from the installation
/// snapshot and the current fixed-prefix tree. Entries created after migration
/// inherit the original prefix-root owner/group. Replaced entries do too; only
/// a stable identity present in both snapshots retains its original owner.
package enum BrewMDMHomebrewOwnershipRestorationPlan {
    private static let prefix = "/opt/homebrew"
    private static let brewExecutable = "/opt/homebrew/bin/brew"
    private static let serviceAccount = "brewmdm"

    package static func make(
        original: HomebrewOwnershipSnapshot,
        current: HomebrewOwnershipSnapshot
    ) throws -> HomebrewOwnershipSnapshot {
        let originalByPath = try index(original)
        let currentByPath = try index(current)
        guard let originalRoot = originalByPath[prefix],
              let currentRoot = currentByPath[prefix],
              originalRoot.kind == .directory,
              currentRoot.kind == .directory,
              originalRoot.stableIdentity == currentRoot.stableIdentity,
              currentByPath[brewExecutable]?.kind == .regularFile,
              let fallbackOwnerID = originalRoot.ownerID,
              let fallbackGroupID = originalRoot.groupID
        else {
            throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
        }

        let serviceOwnerIDs = Set(current.entries.compactMap { entry in
            entry.owner == serviceAccount ? entry.ownerID : nil
        })
        let serviceGroupIDs = Set(current.entries.compactMap { entry in
            entry.group == serviceAccount ? entry.groupID : nil
        })
        guard identityIsSafe(
            name: originalRoot.owner,
            identifier: fallbackOwnerID,
            serviceIdentifiers: serviceOwnerIDs
        ), identityIsSafe(
            name: originalRoot.group,
            identifier: fallbackGroupID,
            serviceIdentifiers: serviceGroupIDs
        ) else {
            throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
        }

        let entries = try current.entries.map { currentEntry in
            let originalEntry = originalByPath[currentEntry.path]
            let retainsOriginalIdentity = originalEntry?.kind == currentEntry.kind
                && originalEntry?.stableIdentity == currentEntry.stableIdentity
            let ownerSource = retainsOriginalIdentity ? originalEntry! : originalRoot
            guard let sourceOwnerID = ownerSource.ownerID,
                  let sourceGroupID = ownerSource.groupID
            else {
                throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
            }

            let targetOwner: (name: String, identifier: UInt32)
            if identityIsSafe(
                name: ownerSource.owner,
                identifier: sourceOwnerID,
                serviceIdentifiers: serviceOwnerIDs
            ) {
                targetOwner = (ownerSource.owner, sourceOwnerID)
            } else {
                targetOwner = (originalRoot.owner, fallbackOwnerID)
            }
            let targetGroup: (name: String, identifier: UInt32)
            if identityIsSafe(
                name: ownerSource.group,
                identifier: sourceGroupID,
                serviceIdentifiers: serviceGroupIDs
            ) {
                targetGroup = (ownerSource.group, sourceGroupID)
            } else {
                targetGroup = (originalRoot.group, fallbackGroupID)
            }
            guard identityIsSafe(
                name: targetOwner.name,
                identifier: targetOwner.identifier,
                serviceIdentifiers: serviceOwnerIDs
            ), identityIsSafe(
                name: targetGroup.name,
                identifier: targetGroup.identifier,
                serviceIdentifiers: serviceGroupIDs
            ) else {
                throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
            }

            return HomebrewOwnershipEntry(
                path: currentEntry.path,
                kind: currentEntry.kind,
                owner: targetOwner.name,
                group: targetGroup.name,
                ownerID: targetOwner.identifier,
                groupID: targetGroup.identifier,
                stableIdentity: currentEntry.stableIdentity
            )
        }
        return HomebrewOwnershipSnapshot(entries: entries)
    }

    package static func matchesExactReadback(
        expected: HomebrewOwnershipSnapshot,
        observed: HomebrewOwnershipSnapshot
    ) -> Bool {
        guard !expected.entries.isEmpty,
              expected.entries.count == observed.entries.count,
              let expectedByPath = try? index(expected),
              let observedByPath = try? index(observed)
        else {
            return false
        }
        return expectedByPath.allSatisfy { path, expectedEntry in
            guard let observedEntry = observedByPath[path] else { return false }
            return expectedEntry.kind == observedEntry.kind
                && expectedEntry.ownerID == observedEntry.ownerID
                && expectedEntry.groupID == observedEntry.groupID
                && expectedEntry.stableIdentity == observedEntry.stableIdentity
        }
    }

    private static func index(
        _ snapshot: HomebrewOwnershipSnapshot
    ) throws -> [String: HomebrewOwnershipEntry] {
        guard !snapshot.entries.isEmpty else {
            throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
        }
        var entries: [String: HomebrewOwnershipEntry] = [:]
        for entry in snapshot.entries {
            guard isWithinPrefix(entry.path),
                  entry.kind != .other,
                  entry.ownerID != nil,
                  entry.groupID != nil,
                  entry.stableIdentity != nil,
                  entries.updateValue(entry, forKey: entry.path) == nil
            else {
                throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
            }
        }
        return entries
    }

    private static func identityIsSafe(
        name: String,
        identifier: UInt32,
        serviceIdentifiers: Set<UInt32>
    ) -> Bool {
        if name == serviceAccount { return false }
        return !name.isEmpty || !serviceIdentifiers.contains(identifier)
    }

    private static func isWithinPrefix(_ path: String) -> Bool {
        guard path == prefix || path.hasPrefix(prefix + "/") else { return false }
        let suffix = path.dropFirst(prefix.count)
        guard suffix.isEmpty || suffix.first == "/" else { return false }
        guard !suffix.isEmpty else { return true }
        return suffix.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

/// Composition root for the two fixed installation operations.
///
/// No path, account, group, command, or argv enters this type. The account
/// lifecycle must reach an independently read-back exact state before the
/// descriptor-relative Homebrew migration is allowed to start.
package struct BrewMDMInstallLifecycle: Sendable {
    private static let prefix = "/opt/homebrew"
    private static let brewExecutable = "/opt/homebrew/bin/brew"
    private static let serviceAccount = "brewmdm"

    private let serviceSystem: any BrewMDMServiceAccountSystem
    private let ownershipSystem: any HomebrewOwnershipMigrationSystem
    private let stateStore: any BrewMDMInstallStateStoring
    private let deviceIdentityKeyRemover: any BrewMDMDeviceIdentityKeyRemoving
    private let stageRecorder: any BrewMDMInstallLifecycleStageRecording

    package init(
        serviceSystem: any BrewMDMServiceAccountSystem,
        ownershipSystem: any HomebrewOwnershipMigrationSystem,
        stateStore: any BrewMDMInstallStateStoring,
        deviceIdentityKeyRemover: any BrewMDMDeviceIdentityKeyRemoving =
            BrewMDMDiscardingDeviceIdentityKeyRemover(),
        stageRecorder: any BrewMDMInstallLifecycleStageRecording =
            BrewMDMDiscardingInstallLifecycleStageRecorder()
    ) {
        self.serviceSystem = serviceSystem
        self.ownershipSystem = ownershipSystem
        self.stateStore = stateStore
        self.deviceIdentityKeyRemover = deviceIdentityKeyRemover
        self.stageRecorder = stageRecorder
    }

    package func install() throws {
        stageRecorder.record(.operationLock)
        try stateStore.withExclusiveOperation {
            try installLocked()
        }
    }

    package func uninstall() throws {
        stageRecorder.record(.operationLock)
        try stateStore.withExclusiveOperation {
            try uninstallLocked()
        }
    }

    private func installLocked() throws {
        stageRecorder.record(.stateRead)
        let existingState: BrewMDMInstallState?
        do {
            existingState = try stateStore.read()
        } catch BrewMDMInstallStateError.absent {
            existingState = nil
        }
        if let existingState {
            try reconcileRecordedInstall(existingState)
            return
        }

        stageRecorder.record(.serviceAccountEnsure)
        let accountOutcome = try BrewMDMServiceAccountLifecycle(system: serviceSystem).ensure()
        let originalOwnership: HomebrewOwnershipSnapshot
        do {
            stageRecorder.record(.homebrewOwnershipInspection)
            originalOwnership = try ownershipSystem.inspectHomebrewOwnership()
        } catch {
            if accountOutcome == .created {
                stageRecorder.record(.serviceAccountRemoval)
                try serviceSystem.removeBrewMDMServiceAccountIfExact()
            }
            throw error
        }
        do {
            stageRecorder.record(.homebrewOwnershipMigration)
            _ = try HomebrewOwnershipMigration(system: ownershipSystem).migrate()
            stageRecorder.record(.stateWrite)
            try stateStore.write(.init(
                createdAccount: accountOutcome == .created,
                ownership: originalOwnership
            ))
        } catch let operationError {
            stageRecorder.record(.installRollback)
            try ownershipSystem.restoreHomebrewOwnership(originalOwnership)
            if accountOutcome == .created {
                stageRecorder.record(.serviceAccountRemoval)
                try serviceSystem.removeBrewMDMServiceAccountIfExact()
            }
            throw operationError
        }
    }

    private func reconcileRecordedInstall(_ state: BrewMDMInstallState) throws {
        stageRecorder.record(.serviceAccountInspection)
        let accountState = try serviceSystem.inspectBrewMDMServiceAccount()
        if accountState == .exact {
            stageRecorder.record(.homebrewOwnershipInspection)
            let current = try ownershipSystem.inspectHomebrewOwnership()
            if installationIsConverged(current) { return }
        }
        if accountState == .teardownInProgress {
            guard state.createdAccount else {
                throw BrewMDMServiceAccountLifecycleError.conflictingAccount
            }
            stageRecorder.record(.serviceAccountRemoval)
            try serviceSystem.removeBrewMDMServiceAccountIfExact()
        }

        stageRecorder.record(.serviceAccountEnsure)
        let accountOutcome = try BrewMDMServiceAccountLifecycle(system: serviceSystem).ensure()
        if accountOutcome == .created, !state.createdAccount {
            stageRecorder.record(.stateWrite)
            try stateStore.write(.init(createdAccount: true, ownership: state.ownership))
        }
        stageRecorder.record(.homebrewOwnershipMigration)
        _ = try HomebrewOwnershipMigration(system: ownershipSystem).migrate()
    }

    private func uninstallLocked() throws {
        stageRecorder.record(.stateRead)
        let state = try stateStore.read()
        stageRecorder.record(.homebrewOwnershipInspection)
        let currentOwnership = try ownershipSystem.inspectHomebrewOwnership()
        stageRecorder.record(.homebrewOwnershipRestorationPlanning)
        let restoration = try BrewMDMHomebrewOwnershipRestorationPlan.make(
            original: state.ownership,
            current: currentOwnership
        )
        stageRecorder.record(.homebrewOwnershipRestoration)
        try ownershipSystem.restoreHomebrewOwnership(restoration)
        stageRecorder.record(.homebrewOwnershipRestorationReadback)
        let restoredOwnership: HomebrewOwnershipSnapshot
        do {
            restoredOwnership = try ownershipSystem.inspectHomebrewOwnership()
        } catch {
            throw HomebrewOwnershipMigrationError.readbackFailed
        }
        guard BrewMDMHomebrewOwnershipRestorationPlan.matchesExactReadback(
            expected: restoration,
            observed: restoredOwnership
        ) else {
            throw HomebrewOwnershipMigrationError.readbackFailed
        }
        if state.createdAccount {
            stageRecorder.record(.serviceAccountRemoval)
            try serviceSystem.removeBrewMDMServiceAccountIfExact()
        }
        stageRecorder.record(.deviceIdentityKeyRemoval)
        try deviceIdentityKeyRemover.removeDeviceIdentityKeyIfPresent()
        stageRecorder.record(.stateRemoval)
        try stateStore.remove()
    }

    private func installationIsConverged(_ snapshot: HomebrewOwnershipSnapshot) -> Bool {
        guard !snapshot.entries.isEmpty else { return false }
        var paths = Set<String>()
        var hasPrefix = false
        var hasBrew = false
        for entry in snapshot.entries {
            guard paths.insert(entry.path).inserted,
                  entry.path == Self.prefix || entry.path.hasPrefix(Self.prefix + "/"),
                  entry.stableIdentity != nil,
                  entry.owner == Self.serviceAccount,
                  entry.group == Self.serviceAccount
            else { return false }
            if entry.path == Self.prefix {
                guard entry.kind == .directory else { return false }
                hasPrefix = true
            }
            if entry.path == Self.brewExecutable {
                guard entry.kind == .regularFile else { return false }
                hasBrew = true
            }
        }
        return hasPrefix && hasBrew
    }
}
