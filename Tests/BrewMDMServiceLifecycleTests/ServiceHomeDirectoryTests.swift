import Darwin
import Foundation
import Testing
@testable import BrewMDMServiceLifecycle

@Suite("BrewMDM service home directory")
struct ServiceHomeDirectoryTests {
    @Test("an exact descriptor-relative service home is accepted")
    func exactHomeIsAccepted() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)

        #expect(fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }

    @Test("creation rollback refuses a replacement at the fixed home name", arguments: [false, true])
    func creationRollbackRejectsReplacement(adopted: Bool) throws {
        let fixture = try ServiceHomeDirectoryFixture()
        if adopted { try fixture.createHome(mode: S_IRWXU) }
        let identity = try fixture.createWithIdentity(
            intendedUserID: geteuid(),
            intendedGroupID: getegid()
        )
        try fixture.replaceHomeDirectory()

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try fixture.rollbackCreation(identity: identity)
        }
        #expect(!fixture.homeIsAbsent())
    }

    @Test("a missing service home is rejected")
    func missingHomeIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()

        #expect(!fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }

    @Test("a symlink service home is rejected without following it")
    func symlinkHomeIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        let target = fixture.parentURL.appending(path: "target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: fixture.homeURL, withDestinationURL: target)

        #expect(!fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }

    @Test("a service home with a different expected owner is rejected")
    func wrongOwnerIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let wrongUser = geteuid() == uid_t.max ? 0 : geteuid() + 1

        #expect(!fixture.isExact(expectedUserID: wrongUser, expectedGroupID: getegid()))
    }

    @Test("a service home with a non-private mode is rejected")
    func wrongModeIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU | S_IRGRP)

        #expect(!fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }

    @Test("an exact non-empty nested service home is removed")
    func exactNonEmptyNestedHomeIsRemoved() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let keychains = fixture.homeURL
            .appending(path: "Library", directoryHint: .isDirectory)
            .appending(path: "Keychains", directoryHint: .isDirectory)
        let dynamicKeychain = keychains.appending(
            path: "\(UUID().uuidString).keychain-db",
            directoryHint: .notDirectory
        )
        try FileManager.default.createDirectory(at: keychains, withIntermediateDirectories: true)
        try Data("keychain".utf8).write(to: dynamicKeychain)

        try fixture.removeIfExact(expectedUserID: geteuid(), expectedGroupID: getegid())

        #expect(fixture.homeIsAbsent())
    }

    @Test("a symlink in the service home is unlinked without touching its target")
    func descendantSymlinkIsRemovedWithoutFollowingIt() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let outsideDirectory = fixture.parentURL.appending(path: "outside", directoryHint: .isDirectory)
        let outsideFile = outsideDirectory.appending(path: "keep", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: false)
        try Data("outside".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(
            at: fixture.homeURL.appending(path: "escape"),
            withDestinationURL: outsideDirectory
        )

        try fixture.removeIfExact(expectedUserID: geteuid(), expectedGroupID: getegid())

        #expect(FileManager.default.fileExists(atPath: outsideFile.path))
        #expect(fixture.homeIsAbsent())
    }

    @Test("an unsupported service-home entry fails closed")
    func unsupportedEntryIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let fifo = fixture.homeURL.appending(path: "unsupported-fifo")
        guard mkfifo(fifo.path, S_IRUSR | S_IWUSR) == 0 else { throw POSIXError(.EIO) }

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try fixture.removeIfExact(expectedUserID: geteuid(), expectedGroupID: getegid())
        }
        #expect(FileManager.default.fileExists(atPath: fifo.path))
        #expect(!fixture.homeIsAbsent())
    }

    @Test("the entry bound is checked before any service-home content is removed")
    func entryBoundFailsBeforeRemoval() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let first = fixture.homeURL.appending(path: "first")
        let second = fixture.homeURL.appending(path: "second")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try fixture.removeIfExact(
                expectedUserID: geteuid(),
                expectedGroupID: getegid(),
                limits: .init(maximumTraversalDepth: 4, maximumTraversalEntries: 1)
            )
        }

        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
        #expect(!fixture.homeIsAbsent())
    }

    @Test("the depth bound is checked before any service-home content is removed")
    func depthBoundFailsBeforeRemoval() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let nested = fixture.homeURL.appending(path: "nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try fixture.removeIfExact(
                expectedUserID: geteuid(),
                expectedGroupID: getegid(),
                limits: .init(maximumTraversalDepth: 1, maximumTraversalEntries: 2)
            )
        }

        #expect(FileManager.default.fileExists(atPath: nested.path))
        #expect(!fixture.homeIsAbsent())
    }

    @Test("an interrupted creation, an empty private home still owned by its creator, is adopted")
    func interruptedCreationIsAdopted() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        var before = stat()
        #expect(lstat(fixture.homeURL.path, &before) == 0)
        var ownershipChanges: [String] = []

        let identity = try fixture.create { _, user, group in
            ownershipChanges.append("\(user):\(group)")
            return 0
        }

        #expect(identity != nil)
        #expect(ownershipChanges == ["\(geteuid()):\(getegid())"])
        #expect(fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
        // Rollback of adoption must retain the same prior home.
        try fixture.rollbackCreation(identity: try #require(identity))
        var after = stat()
        #expect(lstat(fixture.homeURL.path, &after) == 0)
        #expect(after.st_dev == before.st_dev && after.st_ino == before.st_ino)
        #expect(after.st_mode == before.st_mode)
        #expect(after.st_uid == before.st_uid && after.st_gid == before.st_gid)
    }

    @Test("an interrupted creation already owned by the intended identity is adopted")
    func interruptedCreationAlreadyOwnedByIntendedIdentityIsAdopted() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let otherCaller = geteuid() == uid_t.max ? 0 : geteuid() + 1

        let identity = try fixture.create(callerUserID: otherCaller)

        #expect(identity != nil)
        #expect(fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }

    @Test("an existing service home with content is refused and left alone")
    func nonEmptyExistingHomeIsRefused() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let existing = fixture.homeURL.appending(path: "existing", directoryHint: .notDirectory)
        try Data("kept".utf8).write(to: existing)
        var ownershipChanges = 0

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            _ = try fixture.create { _, _, _ in
                ownershipChanges += 1
                return 0
            }
        }

        #expect(ownershipChanges == 0)
        #expect(FileManager.default.fileExists(atPath: existing.path))
    }

    @Test("an existing service home with a non-private mode is refused and left alone")
    func nonPrivateExistingHomeIsRefused() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        let mode = S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH
        try fixture.createHome(mode: mode)
        var ownershipChanges = 0

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            _ = try fixture.create { _, _, _ in
                ownershipChanges += 1
                return 0
            }
        }

        var status = stat()
        #expect(lstat(fixture.homeURL.path, &status) == 0)
        #expect(ownershipChanges == 0)
        #expect(status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO) == mode)
    }

    @Test("a symlink at the service home name is refused without following it")
    func symlinkExistingHomeIsRefused() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        let target = fixture.parentURL.appending(path: "target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: fixture.homeURL, withDestinationURL: target)
        var ownershipChanges = 0

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            _ = try fixture.create { _, _, _ in
                ownershipChanges += 1
                return 0
            }
        }

        var status = stat()
        #expect(lstat(fixture.homeURL.path, &status) == 0)
        #expect(ownershipChanges == 0)
        #expect((status.st_mode & S_IFMT) == S_IFLNK)
    }

    @Test("an existing service home owned by a foreign identity is refused and left alone")
    func foreignOwnerExistingHomeIsRefused() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let foreignUser = geteuid() == uid_t.max ? 0 : geteuid() + 1
        let intendedUser = foreignUser == uid_t.max ? 0 : foreignUser + 1
        var ownershipChanges = 0

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            _ = try fixture.create(callerUserID: foreignUser, intendedUserID: intendedUser) { _, _, _ in
                ownershipChanges += 1
                return 0
            }
        }

        #expect(ownershipChanges == 0)
        #expect(fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }
}

private final class ServiceHomeDirectoryFixture {
    let parentURL: URL
    let homeURL: URL

    init() throws {
        parentURL = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-service-home-\(UUID().uuidString)", directoryHint: .isDirectory)
        homeURL = parentURL.appending(path: "brewmdm", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: parentURL) }

    func createHome(mode: mode_t) throws {
        guard mkdir(homeURL.path, mode) == 0,
              chmod(homeURL.path, mode) == 0,
              lchown(homeURL.path, geteuid(), getegid()) == 0
        else { throw POSIXError(.EIO) }
    }

    func createWithIdentity(
        intendedUserID: uid_t,
        intendedGroupID: gid_t
    ) throws -> BrewMDMServiceHomeDirectoryCreationIdentity {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(parent) }
        var identity: BrewMDMServiceHomeDirectoryCreationIdentity?
        try BrewMDMServiceHomeDirectory.create(
            parentDescriptor: parent,
            intendedUserID: intendedUserID,
            intendedGroupID: intendedGroupID,
            createdIdentity: &identity
        )
        guard let identity else { throw POSIXError(.EIO) }
        return identity
    }

    func create(
        callerUserID: uid_t = geteuid(),
        intendedUserID: uid_t = geteuid(),
        changeOwner: (Int32, uid_t, gid_t) -> Int32 = { fchown($0, $1, $2) }
    ) throws -> BrewMDMServiceHomeDirectoryCreationIdentity? {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(parent) }
        var identity: BrewMDMServiceHomeDirectoryCreationIdentity?
        try BrewMDMServiceHomeDirectory.create(
            parentDescriptor: parent,
            intendedUserID: intendedUserID,
            intendedGroupID: getegid(),
            createdIdentity: &identity,
            callerUserID: callerUserID,
            callerGroupID: getegid(),
            changeOwner: changeOwner
        )
        return identity
    }

    func replaceHomeDirectory() throws {
        let original = parentURL.appending(path: "original", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: homeURL, to: original)
        try createHome(mode: S_IRWXU)
    }

    func isExact(expectedUserID: uid_t, expectedGroupID: gid_t) -> Bool {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { return false }
        defer { _ = close(parent) }
        return BrewMDMServiceHomeDirectory.isExact(
            parentDescriptor: parent,
            expectedUserID: expectedUserID,
            expectedGroupID: expectedGroupID
        )
    }

    func removeIfExact(
        expectedUserID: uid_t,
        expectedGroupID: gid_t,
        limits: BrewMDMServiceHomeDirectoryRemovalLimits = .production
    ) throws {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(parent) }
        try BrewMDMServiceHomeDirectory.removeIfExact(
            parentDescriptor: parent,
            expectedUserID: expectedUserID,
            expectedGroupID: expectedGroupID,
            limits: limits
        )
    }

    func rollbackCreation(
        identity: BrewMDMServiceHomeDirectoryCreationIdentity
    ) throws {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(parent) }
        try BrewMDMServiceHomeDirectory.rollbackCreation(
            parentDescriptor: parent,
            identity: identity
        )
    }

    func homeIsAbsent() -> Bool {
        var status = stat()
        if lstat(homeURL.path, &status) == 0 { return false }
        return errno == ENOENT
    }
}
