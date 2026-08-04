package enum HomebrewOwnershipEntryKind: Equatable, Sendable {
    case directory
    case regularFile
    case symbolicLink
    case other
}

package struct HomebrewOwnershipStableIdentity: Equatable, Sendable {
    package let deviceID: UInt64
    package let inode: UInt64

    package init(deviceID: UInt64, inode: UInt64) {
        self.deviceID = deviceID
        self.inode = inode
    }
}

package struct HomebrewOwnershipEntry: Equatable, Sendable {
    package let path: String
    package let kind: HomebrewOwnershipEntryKind
    package let owner: String
    package let group: String
    package let ownerID: UInt32?
    package let groupID: UInt32?
    package let stableIdentity: HomebrewOwnershipStableIdentity?

    package init(
        path: String,
        kind: HomebrewOwnershipEntryKind,
        owner: String,
        group: String,
        ownerID: UInt32? = nil,
        groupID: UInt32? = nil,
        stableIdentity: HomebrewOwnershipStableIdentity? = nil
    ) {
        self.path = path
        self.kind = kind
        self.owner = owner
        self.group = group
        self.ownerID = ownerID
        self.groupID = groupID
        self.stableIdentity = stableIdentity
    }
}

package struct HomebrewOwnershipSnapshot: Equatable, Sendable {
    package let entries: [HomebrewOwnershipEntry]

    package init(entries: [HomebrewOwnershipEntry]) {
        self.entries = entries
    }
}

package enum HomebrewOwnershipMigrationOutcome: Equatable, Sendable {
    case migrated
    case alreadyMigrated
}

package enum HomebrewOwnershipMigrationError: Error, Equatable, Sendable {
    case preflightFailed
    case applyFailed
    case readbackFailed
    case rollbackFailed
}

/// Closed installation boundary for ownership of the fixed Homebrew prefix.
///
/// There is deliberately no path, owner, group, command, or argv parameter.
/// An adapter can only inspect, apply, or restore the `/opt/homebrew` plan.
package protocol HomebrewOwnershipMigrationSystem: Sendable {
    func inspectHomebrewOwnership() throws -> HomebrewOwnershipSnapshot
    func applyBrewMDMHomebrewOwnership(from snapshot: HomebrewOwnershipSnapshot) throws
    func restoreHomebrewOwnership(_ snapshot: HomebrewOwnershipSnapshot) throws
}

package struct HomebrewOwnershipMigration: Sendable {
    private static let prefix = "/opt/homebrew"
    private static let brewExecutable = "/opt/homebrew/bin/brew"
    private static let serviceAccount = "brewmdm"

    private let system: any HomebrewOwnershipMigrationSystem

    package init(system: any HomebrewOwnershipMigrationSystem) {
        self.system = system
    }

    package func migrate() throws -> HomebrewOwnershipMigrationOutcome {
        let before = try preflight()
        if isMigrated(before) {
            let readback = try readBack()
            guard isMigrated(readback), hasSameStableTopology(before, readback) else {
                throw HomebrewOwnershipMigrationError.readbackFailed
            }
            return .alreadyMigrated
        }

        do {
            try system.applyBrewMDMHomebrewOwnership(from: before)
        } catch {
            try rollback(to: before)
            throw HomebrewOwnershipMigrationError.applyFailed
        }

        do {
            let readback = try readBack()
            guard isMigrated(readback), hasSameStableTopology(before, readback) else {
                throw HomebrewOwnershipMigrationError.readbackFailed
            }
            return .migrated
        } catch {
            try rollback(to: before)
            throw HomebrewOwnershipMigrationError.readbackFailed
        }
    }

    private func preflight() throws -> HomebrewOwnershipSnapshot {
        let snapshot: HomebrewOwnershipSnapshot
        do {
            snapshot = try system.inspectHomebrewOwnership()
        } catch {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        guard validatesExactTarget(snapshot) else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        return snapshot
    }

    private func readBack() throws -> HomebrewOwnershipSnapshot {
        do {
            let snapshot = try system.inspectHomebrewOwnership()
            guard validatesExactTarget(snapshot) else {
                throw HomebrewOwnershipMigrationError.readbackFailed
            }
            return snapshot
        } catch let error as HomebrewOwnershipMigrationError {
            throw error
        } catch {
            throw HomebrewOwnershipMigrationError.readbackFailed
        }
    }

    private func rollback(to before: HomebrewOwnershipSnapshot) throws {
        do {
            try system.restoreHomebrewOwnership(before)
            let restored = try readBack()
            guard restored == before else {
                throw HomebrewOwnershipMigrationError.rollbackFailed
            }
        } catch {
            throw HomebrewOwnershipMigrationError.rollbackFailed
        }
    }

    private func isMigrated(_ snapshot: HomebrewOwnershipSnapshot) -> Bool {
        snapshot.entries.allSatisfy {
            $0.owner == Self.serviceAccount && $0.group == Self.serviceAccount
        }
    }

    private func hasSameStableTopology(
        _ expected: HomebrewOwnershipSnapshot,
        _ observed: HomebrewOwnershipSnapshot
    ) -> Bool {
        let expectedStableEntries = expected.entries.filter { $0.stableIdentity != nil }
        guard !expectedStableEntries.isEmpty else { return true }
        guard expected.entries.count == observed.entries.count else { return false }
        var observedByPath: [String: HomebrewOwnershipEntry] = [:]
        for entry in observed.entries {
            guard observedByPath.updateValue(entry, forKey: entry.path) == nil else { return false }
        }
        return expected.entries.allSatisfy { expectedEntry in
            guard let observedEntry = observedByPath[expectedEntry.path] else { return false }
            return expectedEntry.kind == observedEntry.kind
                && expectedEntry.stableIdentity == observedEntry.stableIdentity
        }
    }

    private func validatesExactTarget(_ snapshot: HomebrewOwnershipSnapshot) -> Bool {
        guard !snapshot.entries.isEmpty else { return false }
        guard snapshot.entries.allSatisfy(isWithinExactPrefix) else { return false }

        let prefixEntries = snapshot.entries.filter { $0.path == Self.prefix }
        guard prefixEntries.count == 1,
              prefixEntries[0].kind == .directory
        else {
            return false
        }

        let brewEntries = snapshot.entries.filter { $0.path == Self.brewExecutable }
        guard brewEntries.count == 1,
              brewEntries[0].kind == .regularFile
        else {
            return false
        }

        return true
    }

    private func isWithinExactPrefix(_ entry: HomebrewOwnershipEntry) -> Bool {
        guard entry.path == Self.prefix || entry.path.hasPrefix(Self.prefix + "/") else {
            return false
        }
        let suffix = entry.path.dropFirst(Self.prefix.count)
        guard suffix.isEmpty || suffix.first == "/" else { return false }
        guard !suffix.isEmpty else { return true }
        let components = suffix.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return components.allSatisfy { component in
            !component.isEmpty && component != "." && component != ".."
        }
    }
}
