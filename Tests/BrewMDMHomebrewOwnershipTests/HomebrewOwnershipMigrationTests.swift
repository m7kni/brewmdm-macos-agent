import Testing
import Darwin
import Foundation
@testable import BrewMDMHomebrewOwnership

@Suite("Homebrew ownership migration")
struct HomebrewOwnershipMigrationTests {
    @Test("a readdir error fails the ownership preflight")
    func readdirErrorFailsPreflight() {
        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            _ = try HomebrewOwnershipDirectoryEntryReader.nextEntry {
                errno = EIO
                return nil
            }
        }
    }

    @Test("a nil readdir result with no errno is EOF")
    func readdirEOFIsAccepted() throws {
        let entry = try HomebrewOwnershipDirectoryEntryReader.nextEntry { nil }

        #expect(entry == nil)
    }

    @Test("the exact Homebrew targets migrate and are independently read back")
    func migratesExactTargets() throws {
        let before = validSnapshot(owner: "installer", group: "staff")
        let after = validSnapshot(owner: "brewmdm", group: "brewmdm")
        let system = OwnershipSystemFixture(snapshots: [before, after])

        let outcome = try HomebrewOwnershipMigration(system: system).migrate()

        #expect(outcome == .migrated)
        #expect(system.applyCalls == 1)
        #expect(system.restoreCalls == 0)
        #expect(system.inspectCalls == 2)
    }

    @Test("a completed migration is idempotent and still independently read back")
    func alreadyMigratedIsIdempotent() throws {
        let migrated = validSnapshot(owner: "brewmdm", group: "brewmdm")
        let system = OwnershipSystemFixture(snapshots: [migrated, migrated])

        let outcome = try HomebrewOwnershipMigration(system: system).migrate()

        #expect(outcome == .alreadyMigrated)
        #expect(system.applyCalls == 0)
        #expect(system.inspectCalls == 2)
    }

    @Test("an inexact prefix is rejected before any ownership change")
    func rejectsInexactPrefixBeforeMutation() {
        let invalid = HomebrewOwnershipSnapshot(entries: [
            .init(path: "/opt/homebrewed", kind: .directory, owner: "installer", group: "staff"),
            .init(path: "/opt/homebrew/bin/brew", kind: .regularFile, owner: "installer", group: "staff"),
        ])
        let system = OwnershipSystemFixture(snapshots: [invalid])

        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            try HomebrewOwnershipMigration(system: system).migrate()
        }
        #expect(system.applyCalls == 0)
        #expect(system.restoreCalls == 0)
    }

    @Test("a partial apply failure restores the original snapshot and reads it back")
    func applyFailureRollsBack() {
        let before = validSnapshot(owner: "installer", group: "staff")
        let system = OwnershipSystemFixture(
            snapshots: [before, before],
            applyError: FixtureError.apply
        )

        #expect(throws: HomebrewOwnershipMigrationError.applyFailed) {
            try HomebrewOwnershipMigration(system: system).migrate()
        }
        #expect(system.restoreCalls == 1)
        #expect(system.inspectCalls == 2)
    }

    @Test("a bad post-apply read-back restores the original snapshot")
    func badReadBackRollsBack() {
        let before = validSnapshot(owner: "installer", group: "staff")
        let notMigrated = validSnapshot(owner: "installer", group: "staff")
        let system = OwnershipSystemFixture(snapshots: [before, notMigrated, before])

        #expect(throws: HomebrewOwnershipMigrationError.readbackFailed) {
            try HomebrewOwnershipMigration(system: system).migrate()
        }
        #expect(system.restoreCalls == 1)
        #expect(system.inspectCalls == 3)
    }

    @Test("a rollback that cannot be independently verified is a distinct failure")
    func rollbackReadBackFailureIsDistinct() {
        let before = validSnapshot(owner: "installer", group: "staff")
        let notMigrated = validSnapshot(owner: "installer", group: "staff")
        let wrongRollback = validSnapshot(owner: "other", group: "other")
        let system = OwnershipSystemFixture(snapshots: [before, notMigrated, wrongRollback])

        #expect(throws: HomebrewOwnershipMigrationError.rollbackFailed) {
            try HomebrewOwnershipMigration(system: system).migrate()
        }
        #expect(system.restoreCalls == 1)
    }

    @Test("a replacement with the desired owner is rolled back, not accepted")
    func replacementAfterApplyFailsClosed() {
        let before = stableSnapshot(owner: "installer", group: "staff", inode: 41)
        let replaced = stableSnapshot(owner: "brewmdm", group: "brewmdm", inode: 42)
        let system = OwnershipSystemFixture(snapshots: [before, replaced, before])

        #expect(throws: HomebrewOwnershipMigrationError.readbackFailed) {
            try HomebrewOwnershipMigration(system: system).migrate()
        }
        #expect(system.restoreCalls == 1)
    }

    @Test("a symlink at either exact authority target fails preflight")
    func exactAuthorityTargetsMayNotBeSymlinks() {
        let symlinkedBrew = HomebrewOwnershipSnapshot(entries: [
            .init(path: "/opt/homebrew", kind: .directory, owner: "installer", group: "staff"),
            .init(path: "/opt/homebrew/bin/brew", kind: .symbolicLink, owner: "installer", group: "staff"),
        ])
        let system = OwnershipSystemFixture(snapshots: [symlinkedBrew])

        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            try HomebrewOwnershipMigration(system: system).migrate()
        }
        #expect(system.applyCalls == 0)
    }

    @Test("an intermediate directory substitution is detected during independent read-back")
    func intermediateComponentReplacementFailsClosed() {
        let before = stableNestedSnapshot(owner: "installer", group: "staff", binInode: 71)
        let substituted = stableNestedSnapshot(owner: "brewmdm", group: "brewmdm", binInode: 72)
        let system = OwnershipSystemFixture(snapshots: [before, substituted, before])

        #expect(throws: HomebrewOwnershipMigrationError.readbackFailed) {
            try HomebrewOwnershipMigration(system: system).migrate()
        }
        #expect(system.restoreCalls == 1)
    }

    @Test("dot components cannot turn a fixed descendant into another target")
    func rejectsTraversalComponentsBeforeMutation() {
        let traversal = HomebrewOwnershipSnapshot(entries: [
            .init(path: "/opt/homebrew", kind: .directory, owner: "installer", group: "staff"),
            .init(path: "/opt/homebrew/../etc", kind: .directory, owner: "installer", group: "staff"),
            .init(path: "/opt/homebrew/bin/brew", kind: .regularFile, owner: "installer", group: "staff"),
        ])
        let system = OwnershipSystemFixture(snapshots: [traversal])

        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            try HomebrewOwnershipMigration(system: system).migrate()
        }
        #expect(system.applyCalls == 0)
    }
}

private func validSnapshot(owner: String, group: String) -> HomebrewOwnershipSnapshot {
    HomebrewOwnershipSnapshot(entries: [
        .init(path: "/opt/homebrew", kind: .directory, owner: owner, group: group),
        .init(path: "/opt/homebrew/bin/brew", kind: .regularFile, owner: owner, group: group),
    ])
}

private func stableSnapshot(owner: String, group: String, inode: UInt64) -> HomebrewOwnershipSnapshot {
    let rootIdentity = HomebrewOwnershipStableIdentity(deviceID: 17, inode: inode)
    return HomebrewOwnershipSnapshot(entries: [
        .init(
            path: "/opt/homebrew",
            kind: .directory,
            owner: owner,
            group: group,
            stableIdentity: rootIdentity
        ),
        .init(
            path: "/opt/homebrew/bin/brew",
            kind: .regularFile,
            owner: owner,
            group: group,
            stableIdentity: .init(deviceID: 17, inode: inode + 1)
        ),
    ])
}

private func stableNestedSnapshot(
    owner: String,
    group: String,
    binInode: UInt64
) -> HomebrewOwnershipSnapshot {
    HomebrewOwnershipSnapshot(entries: [
        .init(
            path: "/opt/homebrew",
            kind: .directory,
            owner: owner,
            group: group,
            stableIdentity: .init(deviceID: 17, inode: 70)
        ),
        .init(
            path: "/opt/homebrew/bin",
            kind: .directory,
            owner: owner,
            group: group,
            stableIdentity: .init(deviceID: 17, inode: binInode)
        ),
        .init(
            path: "/opt/homebrew/bin/brew",
            kind: .regularFile,
            owner: owner,
            group: group,
            stableIdentity: .init(deviceID: 17, inode: 73)
        ),
    ])
}

private final class OwnershipSystemFixture: HomebrewOwnershipMigrationSystem, @unchecked Sendable {
    private var snapshots: [HomebrewOwnershipSnapshot]
    private let applyError: Error?
    private(set) var applyCalls = 0
    private(set) var restoreCalls = 0
    private(set) var inspectCalls = 0

    init(snapshots: [HomebrewOwnershipSnapshot], applyError: Error? = nil) {
        self.snapshots = snapshots
        self.applyError = applyError
    }

    func inspectHomebrewOwnership() throws -> HomebrewOwnershipSnapshot {
        inspectCalls += 1
        guard !snapshots.isEmpty else { throw FixtureError.exhausted }
        return snapshots.removeFirst()
    }

    func applyBrewMDMHomebrewOwnership(from snapshot: HomebrewOwnershipSnapshot) throws {
        applyCalls += 1
        if let applyError { throw applyError }
    }

    func restoreHomebrewOwnership(_ snapshot: HomebrewOwnershipSnapshot) throws {
        restoreCalls += 1
    }
}

private enum FixtureError: Error {
    case apply
    case exhausted
}

@Suite("Homebrew ownership migration file safety")
struct HomebrewOwnershipFileSafetyTests {
    @Test("a hard-linked regular file fails preflight and is left unchanged")
    func migrationRefusesHardLinkedRegularFile() throws {
        let fixture = try OwnershipPrefixFixture()
        try fixture.link(fixture.leaf, to: fixture.outsideAlias)

        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            try fixture.system().inspectBoundHomebrewOwnership()
        }
        try fixture.expectLeaf(mode: 0o644, links: 2)
    }

    @Test("a file hard-linked after inspection is refused at apply and left unchanged")
    func applyRefusesFileLinkedAfterInspection() throws {
        let fixture = try OwnershipPrefixFixture()
        let system = fixture.system()
        let inspection = try system.inspectBoundHomebrewOwnership()
        try fixture.link(fixture.leaf, to: fixture.outsideAlias)

        #expect(throws: HomebrewOwnershipMigrationError.applyFailed) {
            try system.applyBrewMDMHomebrewOwnership(
                from: inspection.snapshot,
                expectedPrefixIdentity: inspection.prefixIdentity
            )
        }
        try fixture.expectLeaf(mode: 0o644, links: 2)
    }

    @Test("hard links that all stay inside the prefix pass inspection as one inode")
    func inspectionAcceptsHardLinksInsidePrefix() throws {
        let fixture = try OwnershipPrefixFixture()
        try fixture.link(fixture.leaf, to: fixture.insideAlias)

        let inspection = try fixture.system().inspectBoundHomebrewOwnership()

        let identity = try fixture.leafIdentity()
        let linked = inspection.snapshot.entries.filter { $0.stableIdentity == identity }
        #expect(Set(linked.map(\.path)) == [fixture.leaf.path, fixture.insideAlias.path])
        #expect(linked.allSatisfy { $0.kind == .regularFile })
        try fixture.expectLeaf(mode: 0o644, links: 2)
    }

    @Test("hard links in different directories of the prefix pass inspection")
    func inspectionAcceptsHardLinksAcrossPrefixDirectories() throws {
        let fixture = try OwnershipPrefixFixture()
        let first = try fixture.directory("first")
        let second = try fixture.directory("second")
        try fixture.link(fixture.leaf, to: first.appending(path: "tool"))
        try fixture.link(fixture.leaf, to: second.appending(path: "tool"))

        let inspection = try fixture.system().inspectBoundHomebrewOwnership()

        let identity = try fixture.leafIdentity()
        #expect(Set(inspection.snapshot.entries.filter { $0.stableIdentity == identity }.map(\.path)) == [
            fixture.leaf.path,
            first.appending(path: "tool").path,
            second.appending(path: "tool").path,
        ])
        try fixture.expectLeaf(mode: 0o644, links: 3)
    }

    @Test("an inode with links inside and outside the prefix fails preflight unchanged")
    func inspectionRefusesInodeWithAnyLinkOutsidePrefix() throws {
        let fixture = try OwnershipPrefixFixture()
        try fixture.link(fixture.leaf, to: fixture.insideAlias)
        try fixture.link(fixture.leaf, to: fixture.outsideAlias)

        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            try fixture.system().inspectBoundHomebrewOwnership()
        }
        try fixture.expectLeaf(mode: 0o644, links: 3)
    }

    @Test("a link moved between prefix directories during inspection is not counted twice")
    func inspectionRefusesLinkMovedDuringTraversal() throws {
        let fixture = try OwnershipPrefixFixture()
        let first = try fixture.directory("first")
        let second = try fixture.directory("second")
        try fixture.link(fixture.leaf, to: fixture.outsideAlias)
        #expect(rename(fixture.leaf.path, first.appending(path: "tool").path) == 0)
        let mover = OwnershipLinkMover(directories: [first, second])
        let system = fixture.system(inspectionProbe: { try mover.step($0) })

        // The only link inside the prefix is read in the first directory the
        // traversal visits, then moved into the second before that is read, so
        // the traversal sees two links for an inode that also has one outside.
        // It is then moved to each path just before that path is re-checked.
        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            try system.inspectBoundHomebrewOwnership()
        }
        #expect(mover.sightings.count == 2)
        #expect(Set(mover.sightings).count == 2)
        try fixture.expectLink(at: mover.currentLink, links: 2)
    }

    @Test("apply and restore change a shared inode once and read back the same snapshot")
    func applyAndRestoreChangeSharedInodeOnce() throws {
        let fixture = try OwnershipPrefixFixture()
        #expect(chmod(fixture.leaf.path, 0o6755) == 0)
        try fixture.link(fixture.leaf, to: fixture.insideAlias)
        let mutated = OwnershipMutationRecorder()
        let system = fixture.system(afterRegularFileValidation: { mutated.record($0) })
        let inspection = try system.inspectBoundHomebrewOwnership()
        let linkPaths: Set = [fixture.leaf.path, fixture.insideAlias.path]

        try system.applyBrewMDMHomebrewOwnership(
            from: inspection.snapshot,
            expectedPrefixIdentity: inspection.prefixIdentity
        )

        #expect(mutated.paths.count == 1)
        #expect(mutated.paths.allSatisfy { linkPaths.contains($0) })
        try fixture.expectLeaf(mode: 0o755, links: 2)
        #expect(try fixture.ownershipByPath(system.inspectHomebrewOwnership())
            == fixture.ownershipByPath(inspection.snapshot))

        try system.restoreHomebrewOwnership(
            inspection.snapshot,
            expectedPrefixIdentity: inspection.prefixIdentity
        )

        #expect(mutated.paths.count == 2)
        #expect(mutated.paths.allSatisfy { linkPaths.contains($0) })
        try fixture.expectLeaf(mode: 0o755, links: 2)
        #expect(try fixture.ownershipByPath(system.inspectHomebrewOwnership())
            == fixture.ownershipByPath(inspection.snapshot))
    }

    @Test("the second path of a shared inode is still re-verified before apply succeeds")
    func applyReverifiesSecondPathOfSharedInode() throws {
        let fixture = try OwnershipPrefixFixture()
        try fixture.link(fixture.leaf, to: fixture.insideAlias)
        let inspection = try fixture.system().inspectBoundHomebrewOwnership()
        let identity = try fixture.leafIdentity()
        let linked = inspection.snapshot.entries.filter { $0.stableIdentity == identity }.map(\.path)
        try #require(linked.count == 2)
        let replaced = URL(filePath: linked[1])
        let mutated = OwnershipMutationRecorder()
        let system = fixture.system(afterRegularFileValidation: { path in
            mutated.record(path)
            guard path == linked[0] else { return }
            // Keep the inode's link count at two, so only the second path's
            // own identity check can notice that it now names another file.
            try fixture.link(URL(filePath: linked[0]), to: fixture.prefix.appending(path: ".third-link"))
            try fixture.replace(replaced)
        })

        #expect(throws: HomebrewOwnershipMigrationError.applyFailed) {
            try system.applyBrewMDMHomebrewOwnership(
                from: inspection.snapshot,
                expectedPrefixIdentity: inspection.prefixIdentity
            )
        }
        #expect(mutated.paths == [linked[0]])
        var status = stat()
        #expect(lstat(replaced.path, &status) == 0)
        #expect(status.st_ino != ino_t(identity.inode))
    }

    @Test("a shared inode linked outside the prefix after inspection is refused at apply")
    func applyRefusesSharedInodeLinkedOutsideAfterInspection() throws {
        let fixture = try OwnershipPrefixFixture()
        try fixture.link(fixture.leaf, to: fixture.insideAlias)
        let system = fixture.system()
        let inspection = try system.inspectBoundHomebrewOwnership()
        try fixture.link(fixture.leaf, to: fixture.outsideAlias)

        #expect(throws: HomebrewOwnershipMigrationError.applyFailed) {
            try system.applyBrewMDMHomebrewOwnership(
                from: inspection.snapshot,
                expectedPrefixIdentity: inspection.prefixIdentity
            )
        }
        try fixture.expectLeaf(mode: 0o644, links: 3)
    }

    @Test("set-id bits are cleared before a file is re-owned")
    func migrationClearsSetIDBitsBeforeChown() throws {
        let fixture = try OwnershipPrefixFixture()
        #expect(chmod(fixture.leaf.path, 0o6755) == 0)
        let system = fixture.system()
        let inspection = try system.inspectBoundHomebrewOwnership()

        try system.applyBrewMDMHomebrewOwnership(
            from: inspection.snapshot,
            expectedPrefixIdentity: inspection.prefixIdentity
        )

        try fixture.expectLeaf(mode: 0o755, links: 1)
    }
}

private final class OwnershipPrefixFixture: @unchecked Sendable {
    let prefix: URL
    let leaf: URL
    let outsideAlias: URL
    let insideAlias: URL
    private let outside: URL

    init() throws {
        let base = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        let unique = UUID().uuidString
        prefix = base.appending(path: "brewmdm-ownership-safety-\(unique)", directoryHint: .isDirectory)
        outside = base.appending(path: "brewmdm-ownership-outside-\(unique)", directoryHint: .isDirectory)
        leaf = prefix.appending(path: "regular-leaf")
        outsideAlias = outside.appending(path: "alias")
        insideAlias = prefix.appending(path: "regular-leaf-alias")
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        guard FileManager.default.createFile(atPath: leaf.path, contents: Data("regular".utf8)),
              chmod(leaf.path, 0o644) == 0
        else { throw POSIXError(.EIO) }
    }

    deinit {
        try? FileManager.default.removeItem(at: prefix)
        try? FileManager.default.removeItem(at: outside)
    }

    func system(
        afterRegularFileValidation: @escaping @Sendable (String) throws -> Void = { _ in },
        inspectionProbe: (@Sendable (HomebrewOwnershipInspectionProbe) throws -> Void)? = nil
    ) -> DarwinHomebrewOwnershipMigrationSystem {
        DarwinHomebrewOwnershipMigrationSystem(
            testPrefixPath: prefix.path,
            testUserID: geteuid(),
            testGroupID: getegid(),
            afterRegularFileValidation: afterRegularFileValidation,
            inspectionProbe: inspectionProbe
        )
    }

    func directory(_ name: String) throws -> URL {
        let url = prefix.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    func leafIdentity() throws -> HomebrewOwnershipStableIdentity {
        var status = stat()
        guard lstat(leaf.path, &status) == 0 else { throw POSIXError(.EIO) }
        return .init(deviceID: UInt64(status.st_dev), inode: UInt64(status.st_ino))
    }

    /// Replaces one link of the leaf with a new inode, leaving the leaf's other links in place.
    func replace(_ link: URL) throws {
        let replacement = prefix.appending(path: ".replacement-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: replacement.path, contents: Data("other".utf8)),
              rename(replacement.path, link.path) == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func ownershipByPath(
        _ snapshot: HomebrewOwnershipSnapshot
    ) -> [String: OwnershipReadback] {
        Dictionary(uniqueKeysWithValues: snapshot.entries.map { entry in
            (entry.path, OwnershipReadback(
                kind: entry.kind,
                ownerID: entry.ownerID,
                groupID: entry.groupID,
                stableIdentity: entry.stableIdentity
            ))
        })
    }

    func link(_ existing: URL, to alias: URL) throws {
        guard Darwin.link(existing.path, alias.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func expectLink(at link: URL, links: nlink_t) throws {
        var status = stat()
        #expect(lstat(link.path, &status) == 0)
        #expect(status.st_nlink == links)
        #expect(status.st_uid == geteuid())
        #expect(try Data(contentsOf: link) == Data("regular".utf8))
    }

    func expectLeaf(mode: mode_t, links: nlink_t) throws {
        var status = stat()
        #expect(lstat(leaf.path, &status) == 0)
        #expect(status.st_mode & 0o7777 == mode)
        #expect(status.st_nlink == links)
        #expect(status.st_uid == geteuid())
        #expect(try Data(contentsOf: leaf) == Data("regular".utf8))
    }
}

private struct OwnershipReadback: Equatable {
    let kind: HomebrewOwnershipEntryKind
    let ownerID: UInt32?
    let groupID: UInt32?
    let stableIdentity: HomebrewOwnershipStableIdentity?
}

/// Records each regular-file path the mutation path validated and was about to re-own.
private final class OwnershipMutationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var paths: [String] { lock.withLock { recorded } }

    func record(_ path: String) {
        lock.withLock { recorded.append(path) }
    }
}

/// Moves the one inside-prefix link of a file between two directories while
/// the traversal runs: into whichever directory is visited first, before it
/// is read, then into the other once the first has been read. During the
/// final check it moves the link to each path just before that path is checked.
private final class OwnershipLinkMover: @unchecked Sendable {
    private let lock = NSLock()
    private let directories: [URL]
    private var link: URL
    private var seen: [String] = []

    init(directories: [URL]) {
        self.directories = directories
        link = directories[0].appending(path: "tool")
    }

    var sightings: [String] { lock.withLock { seen } }
    var currentLink: URL { lock.withLock { link } }

    func step(_ step: HomebrewOwnershipInspectionProbe) throws {
        try lock.withLock {
            switch step {
            case .recorded(let path) where path.hasSuffix("/tool"):
                seen.append(path)
            case .recorded(let path):
                guard let directory = directories.first(where: { $0.path == path }) else { return }
                try move(to: directory.appending(path: "tool"))
            case .verifyingHardLink(let path):
                try move(to: URL(filePath: path))
            }
        }
    }

    private func move(to target: URL) throws {
        guard target.path != link.path else { return }
        guard rename(link.path, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        link = target
    }
}
