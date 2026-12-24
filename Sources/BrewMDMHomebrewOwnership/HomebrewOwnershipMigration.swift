import Foundation

package enum HomebrewOwnershipEntryKind: Equatable, Sendable {
    case directory
    case regularFile
    case symbolicLink
    case other
}

package struct HomebrewOwnershipStableIdentity: Hashable, Sendable {
    package let deviceID: UInt64
    package let inode: UInt64

    package init(deviceID: UInt64, inode: UInt64) {
        self.deviceID = deviceID
        self.inode = inode
    }
}

package struct HomebrewOwnershipPrefixIdentity: Equatable, Sendable {
    package let stableIdentity: HomebrewOwnershipStableIdentity
    package let volumeUUID: UUID

    package init(stableIdentity: HomebrewOwnershipStableIdentity, volumeUUID: UUID) {
        self.stableIdentity = stableIdentity
        self.volumeUUID = volumeUUID
    }
}

package struct HomebrewOwnershipEntry: Equatable, Sendable {
    package let path: String

    // The directory supplied these bytes. Swift String equality can merge
    // two different directory entries before the descriptor checks run.
    package var pathBytes: Data { Data(path.utf8) }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.kind == rhs.kind
            && lhs.owner == rhs.owner && lhs.group == rhs.group
            && lhs.ownerID == rhs.ownerID && lhs.groupID == rhs.groupID
            && lhs.stableIdentity == rhs.stableIdentity
    }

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

/// A prefix traversal and its descriptor-bound root provenance. Production
/// callers must obtain both values from one no-follow root descriptor.
package struct HomebrewOwnershipInspection: Equatable, Sendable {
    package let snapshot: HomebrewOwnershipSnapshot
    package let prefixIdentity: HomebrewOwnershipPrefixIdentity

    package init(
        snapshot: HomebrewOwnershipSnapshot,
        prefixIdentity: HomebrewOwnershipPrefixIdentity
    ) {
        self.snapshot = snapshot
        self.prefixIdentity = prefixIdentity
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
    func inspectBoundHomebrewOwnership() throws -> HomebrewOwnershipInspection
    func applyBrewMDMHomebrewOwnership(from snapshot: HomebrewOwnershipSnapshot) throws
    func restoreHomebrewOwnership(_ snapshot: HomebrewOwnershipSnapshot) throws
    func applyBrewMDMHomebrewOwnership(
        from snapshot: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity
    ) throws
    func restoreHomebrewOwnership(
        _ snapshot: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity
    ) throws
}

package extension HomebrewOwnershipMigrationSystem {
    func inspectBoundHomebrewOwnership() throws -> HomebrewOwnershipInspection {
        // A conformer must opt into this stronger operation. Composing the
        // legacy snapshot read with a second identity read would reintroduce
        // the substitution window this boundary closes.
        throw HomebrewOwnershipMigrationError.preflightFailed
    }

    func applyBrewMDMHomebrewOwnership(
        from snapshot: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity _: HomebrewOwnershipPrefixIdentity
    ) throws {
        try applyBrewMDMHomebrewOwnership(from: snapshot)
    }

    func restoreHomebrewOwnership(
        _ snapshot: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity _: HomebrewOwnershipPrefixIdentity
    ) throws {
        try restoreHomebrewOwnership(snapshot)
    }
}

package struct HomebrewOwnershipMigration: Sendable {
    private static let prefix = "/opt/homebrew"
    private static let brewExecutable = "/opt/homebrew/bin/brew"
    private static let serviceAccount = "brewmdm"

    private let system: any HomebrewOwnershipMigrationSystem

    package init(system: any HomebrewOwnershipMigrationSystem) {
        self.system = system
    }

    package func migrate(
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity? = nil
    ) throws -> HomebrewOwnershipMigrationOutcome {
        let before = try preflight()
        if isMigrated(before) {
            let readback = try readBack()
            guard isMigrated(readback), hasSameStableTopology(before, readback) else {
                throw HomebrewOwnershipMigrationError.readbackFailed
            }
            return .alreadyMigrated
        }

        do {
            if let expectedPrefixIdentity {
                try system.applyBrewMDMHomebrewOwnership(
                    from: before,
                    expectedPrefixIdentity: expectedPrefixIdentity
                )
            } else {
                try system.applyBrewMDMHomebrewOwnership(from: before)
            }
        } catch HomebrewOwnershipMigrationError.preflightFailed {
            // Descriptor-bound identity rejection, and the check that every
            // shared inode still has exactly its recorded links, occur before
            // any fchown, so there is no ownership mutation to roll back.
            throw HomebrewOwnershipMigrationError.preflightFailed
        } catch {
            try rollback(to: before, expectedPrefixIdentity: expectedPrefixIdentity)
            throw HomebrewOwnershipMigrationError.applyFailed
        }

        do {
            let readback = try readBack()
            guard isMigrated(readback), hasSameStableTopology(before, readback) else {
                throw HomebrewOwnershipMigrationError.readbackFailed
            }
            return .migrated
        } catch {
            try rollback(to: before, expectedPrefixIdentity: expectedPrefixIdentity)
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
        try Self.requireExactTarget(snapshot)
        return snapshot
    }

    private func readBack() throws -> HomebrewOwnershipSnapshot {
        do {
            let snapshot = try system.inspectHomebrewOwnership()
            guard Self.validatesExactTarget(snapshot) else {
                throw HomebrewOwnershipMigrationError.readbackFailed
            }
            return snapshot
        } catch let error as HomebrewOwnershipMigrationError {
            throw error
        } catch {
            throw HomebrewOwnershipMigrationError.readbackFailed
        }
    }

    private func rollback(
        to before: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity?
    ) throws {
        do {
            if let expectedPrefixIdentity {
                try system.restoreHomebrewOwnership(
                    before,
                    expectedPrefixIdentity: expectedPrefixIdentity
                )
            } else {
                try system.restoreHomebrewOwnership(before)
            }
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
        var observedByPath: [Data: HomebrewOwnershipEntry] = [:]
        for entry in observed.entries {
            guard observedByPath.updateValue(entry, forKey: entry.pathBytes) == nil else { return false }
        }
        return expected.entries.allSatisfy { expectedEntry in
            guard let observedEntry = observedByPath[expectedEntry.pathBytes] else { return false }
            return expectedEntry.kind == observedEntry.kind
                && expectedEntry.stableIdentity == observedEntry.stableIdentity
        }
    }

    /// Refuses an incomplete ownership target without claiming that Homebrew can run.
    package static func requireExactTarget(_ snapshot: HomebrewOwnershipSnapshot) throws {
        guard validatesExactTarget(snapshot) else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
    }

    private static func validatesExactTarget(_ snapshot: HomebrewOwnershipSnapshot) -> Bool {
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

    private static func isWithinExactPrefix(_ entry: HomebrewOwnershipEntry) -> Bool {
        HomebrewOwnershipEntry.relativeComponents(of: entry.path, under: Self.prefix) != nil
    }
}

extension HomebrewOwnershipEntry {
    // A slash and a following combining mark can form one Swift Character.
    package static func relativeComponents(of path: String, under prefix: String) -> [String]? {
        if path.utf8.elementsEqual(prefix.utf8) { return [] }
        let start = (prefix + "/").utf8
        guard path.utf8.starts(with: start) else { return nil }
        let suffix = path.unicodeScalars.dropFirst(prefix.unicodeScalars.count + 1)
        let parts = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else {
            return nil
        }
        return parts
    }
}
