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
    private let outside: URL

    init() throws {
        let base = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        let unique = UUID().uuidString
        prefix = base.appending(path: "brewmdm-ownership-safety-\(unique)", directoryHint: .isDirectory)
        outside = base.appending(path: "brewmdm-ownership-outside-\(unique)", directoryHint: .isDirectory)
        leaf = prefix.appending(path: "regular-leaf")
        outsideAlias = outside.appending(path: "alias")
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

    func system() -> DarwinHomebrewOwnershipMigrationSystem {
        DarwinHomebrewOwnershipMigrationSystem(
            testPrefixPath: prefix.path,
            testUserID: geteuid(),
            testGroupID: getegid(),
            afterRegularFileValidation: { _ in }
        )
    }

    func link(_ existing: URL, to alias: URL) throws {
        guard Darwin.link(existing.path, alias.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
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
