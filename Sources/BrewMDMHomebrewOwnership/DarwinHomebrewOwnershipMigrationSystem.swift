import Darwin
import Foundation

/// Reads one entry from a Homebrew ownership traversal directory.
package enum HomebrewOwnershipDirectoryEntryReader {
    package static func nextEntry(
        _ readDirectory: () -> UnsafeMutablePointer<dirent>?
    ) throws -> UnsafeMutablePointer<dirent>? {
        errno = 0
        guard let entry = readDirectory() else {
            guard errno == 0 else {
                throw HomebrewOwnershipMigrationError.preflightFailed
            }
            return nil
        }
        return entry
    }
}

/// A traversal or mutation step a test can race. `recorded` follows each
/// entry the traversal records, before a directory's own entries are read;
/// `verifyingHardLink` precedes each later check of one hard link (the
/// traversal's final check, and each read of a shared inode's link group
/// during apply and restore);
/// `changedSharedInode` follows the ownership change of an inode with several
/// links, made through the named path, before its link group is checked again.
enum HomebrewOwnershipInspectionProbe: Equatable, Sendable {
    case recorded(String)
    case verifyingHardLink(String)
    case changedSharedInode(String)
}

/// Descriptor-relative implementation for the one fixed Homebrew prefix.
///
/// The only pathname passed to `open` is the fixed prefix root. Every child
/// operation uses an already-validated directory descriptor and a single
/// directory-entry name with no-follow semantics.
///
/// A regular file with several hard links is accepted only when the traversal
/// saw every one of its links inside the prefix, and saw them all at once:
/// each directory holding a link, and the inode itself, must be unchanged from
/// before it was read until after the whole traversal. Apply and restore then
/// prove the inode's whole recorded link group is still in place before any
/// change, change it through its first path, prove the group again, and only
/// re-verify the other paths.
package final class DarwinHomebrewOwnershipMigrationSystem: HomebrewOwnershipMigrationSystem, Sendable {
    private struct VolumeAttributes {
        var length: UInt32 = 0
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    /// The directory a traversal is reading, as it was before its first entry was read.
    private struct DirectoryReading {
        let identity: HomebrewOwnershipStableIdentity
        let change: timespec
    }

    /// One link of a regular file whose link count is above one.
    private struct HardLinkSighting {
        let path: String
        let directory: DirectoryReading
        let name: String
        let links: nlink_t
        let change: timespec
    }

    private struct HardLinkName: Hashable {
        let directory: HomebrewOwnershipStableIdentity
        let name: String
    }

    /// What one traversal has recorded so far.
    private struct Traversal {
        var entries: [HomebrewOwnershipEntry] = []
        var hardLinks: [HomebrewOwnershipStableIdentity: [HardLinkSighting]] = [:]
    }

    /// The journal for one apply or restore pass, and the shared inodes it has
    /// already changed.
    private struct MutationPass {
        let journal: [Data: HomebrewOwnershipEntry]
        /// Every snapshot path naming each regular-file inode, in snapshot order.
        let linkGroups: [HomebrewOwnershipStableIdentity: [String]]
        var changedInodes = Set<HomebrewOwnershipStableIdentity>()

        /// The recorded paths of `entry`'s inode, and whether an earlier path
        /// in this pass already changed it.
        mutating func links(for entry: HomebrewOwnershipEntry) -> (group: [String], alreadyChanged: Bool) {
            guard entry.kind == .regularFile, let identity = entry.stableIdentity else {
                return ([entry.path], false)
            }
            return (linkGroups[identity] ?? [entry.path], !changedInodes.insert(identity).inserted)
        }

        /// The inodes the snapshot records under more than one path.
        var sharedLinkGroups: [(HomebrewOwnershipStableIdentity, [String])] {
            linkGroups.filter { $0.value.count > 1 }.map { ($0.key, $0.value) }
        }
    }

    /// One shared inode's recorded link group, and the error a check of it raises.
    private struct LinkGroupCheck {
        let identity: HomebrewOwnershipStableIdentity
        let paths: [String]
        let journal: [Data: HomebrewOwnershipEntry]
        let failure: HomebrewOwnershipMigrationError
    }

    /// Where one recorded link of a shared inode was found: the change times
    /// of the directory holding it and of the inode.
    private struct LinkReading {
        let directoryChange: timespec
        let inodeChange: timespec
    }

    private static let fixedPrefixPath = "/opt/homebrew"
    private static let serviceAccount = "brewmdm"
    private static let maximumTraversalDepth = 128
    private static let maximumTraversalEntries = 1_000_000

    private let prefixPath: String
    private let fixedAccountIDs: (userID: uid_t, groupID: gid_t)?
    private let afterRegularFileValidation: (@Sendable (String) throws -> Void)?
    private let inspectionProbe: (@Sendable (HomebrewOwnershipInspectionProbe) throws -> Void)?

    package init() {
        prefixPath = Self.fixedPrefixPath
        fixedAccountIDs = nil
        afterRegularFileValidation = nil
        inspectionProbe = nil
    }

    /// Test seam. `afterRegularFileValidation` runs for each regular file the
    /// mutation path is about to re-own, after its pathname checks and before
    /// it is opened; `inspectionProbe` sees each traversal step that a
    /// concurrent change could race.
    init(
        testPrefixPath: String,
        testUserID: uid_t,
        testGroupID: gid_t,
        afterRegularFileValidation: @escaping @Sendable (String) throws -> Void,
        inspectionProbe: (@Sendable (HomebrewOwnershipInspectionProbe) throws -> Void)? = nil
    ) {
        prefixPath = testPrefixPath
        fixedAccountIDs = (testUserID, testGroupID)
        self.afterRegularFileValidation = afterRegularFileValidation
        self.inspectionProbe = inspectionProbe
    }

    package func inspectHomebrewOwnership() throws -> HomebrewOwnershipSnapshot {
        try inspectBoundHomebrewOwnership().snapshot
    }

    package func inspectBoundHomebrewOwnership() throws -> HomebrewOwnershipInspection {
        try withOpenPrefix { rootDescriptor, rootStatus in
            let identity = try prefixIdentity(descriptor: rootDescriptor, status: rootStatus)
            var traversal = Traversal()
            try appendEntry(
                path: prefixPath,
                status: rootStatus,
                expectedDevice: rootStatus.st_dev,
                into: &traversal.entries
            )
            try enumerate(
                directoryDescriptor: rootDescriptor,
                displayPath: prefixPath,
                expectedDevice: rootStatus.st_dev,
                depth: 0,
                into: &traversal
            )
            try verifyHardLinksStayInsidePrefix(traversal, rootDescriptor: rootDescriptor)
            return HomebrewOwnershipInspection(
                snapshot: HomebrewOwnershipSnapshot(entries: traversal.entries),
                prefixIdentity: identity
            )
        }
    }

    package func applyBrewMDMHomebrewOwnership(from _: HomebrewOwnershipSnapshot) throws {
        // Production Darwin mutations are never allowed through the legacy,
        // identity-unbound protocol entry point.
        throw HomebrewOwnershipMigrationError.preflightFailed
    }

    package func applyBrewMDMHomebrewOwnership(
        from snapshot: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity
    ) throws {
        let account = try serviceAccountIDs()
        try withOpenPrefix { rootDescriptor, rootStatus in
            try attestMutationDescriptor(
                rootDescriptor,
                status: rootStatus,
                expected: expectedPrefixIdentity
            )
            var pass = try MutationPass(
                journal: journalIndex(snapshot, rootStatus: rootStatus),
                linkGroups: regularFileLinkGroups(snapshot)
            )
            // Nothing has changed yet, so a refusal here is a preflight
            // failure and needs no rollback.
            try verifySharedLinkGroups(pass, rootDescriptor: rootDescriptor, failure: .preflightFailed)
            for entry in snapshot.entries {
                try update(
                    entry: entry,
                    rootDescriptor: rootDescriptor,
                    pass: &pass,
                    ownerID: account.userID,
                    groupID: account.groupID
                )
            }
        }
    }

    package func restoreHomebrewOwnership(_: HomebrewOwnershipSnapshot) throws {
        // Production Darwin mutations are never allowed through the legacy,
        // identity-unbound protocol entry point.
        throw HomebrewOwnershipMigrationError.preflightFailed
    }

    package func restoreHomebrewOwnership(
        _ snapshot: HomebrewOwnershipSnapshot,
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity
    ) throws {
        try withOpenPrefix { rootDescriptor, rootStatus in
            try attestMutationDescriptor(
                rootDescriptor,
                status: rootStatus,
                expected: expectedPrefixIdentity
            )
            var pass = try MutationPass(
                journal: journalIndex(snapshot, rootStatus: rootStatus),
                linkGroups: regularFileLinkGroups(snapshot)
            )
            try verifySharedLinkGroups(pass, rootDescriptor: rootDescriptor, failure: .applyFailed)
            for entry in snapshot.entries {
                guard let ownerID = entry.ownerID, let groupID = entry.groupID else {
                    throw HomebrewOwnershipMigrationError.rollbackFailed
                }
                try update(
                    entry: entry,
                    rootDescriptor: rootDescriptor,
                    pass: &pass,
                    ownerID: uid_t(ownerID),
                    groupID: gid_t(groupID)
                )
            }
        }
    }

    private func attestMutationDescriptor(
        _ descriptor: Int32,
        status: stat,
        expected: HomebrewOwnershipPrefixIdentity
    ) throws {
        guard try prefixIdentity(descriptor: descriptor, status: status) == expected else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
    }

    private func prefixIdentity(
        descriptor: Int32,
        status: stat
    ) throws -> HomebrewOwnershipPrefixIdentity {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID)
        var result = VolumeAttributes()
        guard fgetattrlist(
                  descriptor,
                  &attributes,
                  &result,
                  MemoryLayout<VolumeAttributes>.size,
                  0
              ) == 0,
              result.length == MemoryLayout<VolumeAttributes>.size
        else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        return HomebrewOwnershipPrefixIdentity(
            stableIdentity: stableIdentity(status),
            volumeUUID: UUID(uuid: result.uuid)
        )
    }

    private func withOpenPrefix<Result>(
        _ body: (Int32, stat) throws -> Result
    ) throws -> Result {
        let descriptor = open(prefixPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw HomebrewOwnershipMigrationError.preflightFailed }
        defer { _ = close(descriptor) }

        var status = stat()
        guard fstat(descriptor, &status) == 0, fileKind(status) == .directory else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        return try body(descriptor, status)
    }

    private func enumerate(
        directoryDescriptor: Int32,
        displayPath: String,
        expectedDevice: dev_t,
        depth: Int,
        into traversal: inout Traversal
    ) throws {
        guard depth < Self.maximumTraversalDepth else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }

        // Read the directory's change time before its first entry, so a link
        // moved into or out of it while it is read is detected afterwards.
        var directoryStatus = stat()
        guard fstat(directoryDescriptor, &directoryStatus) == 0,
              fileKind(directoryStatus) == .directory,
              directoryStatus.st_dev == expectedDevice
        else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        let reading = DirectoryReading(
            identity: stableIdentity(directoryStatus),
            change: directoryStatus.st_ctimespec
        )

        let duplicate = fcntl(directoryDescriptor, F_DUPFD_CLOEXEC, 3)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = close(duplicate) }
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        defer { _ = closedir(directory) }

        while let rawEntry = try HomebrewOwnershipDirectoryEntryReader.nextEntry({ readdir(directory) }) {
            guard let name = directoryEntryName(rawEntry) else {
                throw HomebrewOwnershipMigrationError.preflightFailed
            }
            guard name != ".", name != "..", !name.isEmpty, !name.contains("/") else {
                if name == "." || name == ".." { continue }
                throw HomebrewOwnershipMigrationError.preflightFailed
            }
            guard traversal.entries.count < Self.maximumTraversalEntries else {
                throw HomebrewOwnershipMigrationError.preflightFailed
            }

            var status = stat()
            guard name.withCString({ fstatat(directoryDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW) }) == 0,
                  status.st_dev == expectedDevice
            else {
                throw HomebrewOwnershipMigrationError.preflightFailed
            }

            let childPath = displayPath + "/" + name
            try appendEntry(
                path: childPath,
                status: status,
                expectedDevice: expectedDevice,
                into: &traversal.entries
            )
            if fileKind(status) == .regularFile, status.st_nlink > 1 {
                traversal.hardLinks[stableIdentity(status), default: []].append(HardLinkSighting(
                    path: childPath,
                    directory: reading,
                    name: name,
                    links: status.st_nlink,
                    change: status.st_ctimespec
                ))
            }
            try probe(.recorded(childPath))
            if fileKind(status) == .directory {
                let childDescriptor = name.withCString {
                    openat(
                        directoryDescriptor,
                        $0,
                        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RESOLVE_BENEATH
                    )
                }
                guard childDescriptor >= 0 else {
                    throw HomebrewOwnershipMigrationError.preflightFailed
                }
                defer { _ = close(childDescriptor) }

                var reopened = stat()
                guard fstat(childDescriptor, &reopened) == 0,
                      stableIdentity(reopened) == stableIdentity(status),
                      reopened.st_dev == expectedDevice
                else {
                    throw HomebrewOwnershipMigrationError.preflightFailed
                }
                try enumerate(
                    directoryDescriptor: childDescriptor,
                    displayPath: childPath,
                    expectedDevice: expectedDevice,
                    depth: depth + 1,
                    into: &traversal
                )
            }
        }
    }

    private func appendEntry(
        path: String,
        status: stat,
        expectedDevice: dev_t,
        into entries: inout [HomebrewOwnershipEntry]
    ) throws {
        guard status.st_dev == expectedDevice,
              let kind = fileKind(status)
        else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        entries.append(
            HomebrewOwnershipEntry(
                path: path,
                kind: kind,
                // A first install must bind the snapshot before it creates
                // the account. The former service UID/GID can therefore be
                // intentionally unmapped at this point; numeric provenance
                // remains authoritative for restoration.
                owner: ownerName(status.st_uid) ?? "",
                group: groupName(status.st_gid) ?? "",
                ownerID: UInt32(status.st_uid),
                groupID: UInt32(status.st_gid),
                stableIdentity: stableIdentity(status)
            )
        )
    }

    /// Refuses any regular file with a link the traversal did not see.
    ///
    /// Counting links is only sound if they were all present at one moment: a
    /// link renamed from a directory already read into one not yet read would
    /// otherwise be counted twice while the inode keeps a link outside the
    /// prefix. Every directory holding a link, and the inode, must therefore
    /// be unchanged from before it was read until this check, which runs after
    /// the whole traversal, so each link existed at the traversal's end.
    private func verifyHardLinksStayInsidePrefix(
        _ traversal: Traversal,
        rootDescriptor: Int32
    ) throws {
        guard !traversal.hardLinks.isEmpty else { return }
        var directories: [Data: HomebrewOwnershipEntry] = [:]
        for entry in traversal.entries where entry.kind == .directory {
            directories[entry.pathBytes] = entry
        }
        for (identity, sightings) in traversal.hardLinks {
            guard let first = sightings.first,
                  sightings.count == Int(first.links),
                  Set(sightings.map {
                      HardLinkName(directory: $0.directory.identity, name: $0.name)
                  }).count == sightings.count
            else {
                throw HomebrewOwnershipMigrationError.preflightFailed
            }
            for sighting in sightings {
                guard sighting.links == first.links,
                      sameInstant(sighting.change, first.change),
                      let components = try? relativeComponents(for: sighting.path),
                      components.last == sighting.name
                else {
                    throw HomebrewOwnershipMigrationError.preflightFailed
                }
                try probe(.verifyingHardLink(sighting.path))
                try withParentDescriptor(
                    rootDescriptor: rootDescriptor,
                    components: components,
                    journal: directories,
                    failure: .preflightFailed
                ) { parentDescriptor, leaf in
                    var directoryStatus = stat()
                    var leafStatus = stat()
                    guard fstat(parentDescriptor, &directoryStatus) == 0,
                          stableIdentity(directoryStatus) == sighting.directory.identity,
                          sameInstant(directoryStatus.st_ctimespec, sighting.directory.change),
                          leaf.withCString({
                              fstatat(parentDescriptor, $0, &leafStatus, AT_SYMLINK_NOFOLLOW)
                          }) == 0,
                          stableIdentity(leafStatus) == identity,
                          fileKind(leafStatus) == .regularFile,
                          leafStatus.st_nlink == first.links,
                          sameInstant(leafStatus.st_ctimespec, first.change)
                    else {
                        throw HomebrewOwnershipMigrationError.preflightFailed
                    }
                }
            }
        }
    }

    /// The snapshot paths naming each regular-file inode. Inspection recorded
    /// every link of a shared inode, so the number of paths is its expected
    /// link count. Every path of one inode must carry one target owner and group.
    private func regularFileLinkGroups(
        _ snapshot: HomebrewOwnershipSnapshot
    ) throws -> [HomebrewOwnershipStableIdentity: [String]] {
        var groups: [HomebrewOwnershipStableIdentity: [String]] = [:]
        var owners: [HomebrewOwnershipStableIdentity: (UInt32?, UInt32?)] = [:]
        for entry in snapshot.entries where entry.kind == .regularFile {
            guard let identity = entry.stableIdentity else {
                throw HomebrewOwnershipMigrationError.preflightFailed
            }
            if let owner = owners[identity] {
                guard owner.0 == entry.ownerID, owner.1 == entry.groupID else {
                    throw HomebrewOwnershipMigrationError.preflightFailed
                }
            } else {
                owners[identity] = (entry.ownerID, entry.groupID)
            }
            groups[identity, default: []].append(entry.path)
        }
        return groups
    }

    /// Proves, before the pass changes anything, that every shared inode still
    /// has exactly its recorded links, all inside the prefix.
    private func verifySharedLinkGroups(
        _ pass: MutationPass,
        rootDescriptor: Int32,
        failure: HomebrewOwnershipMigrationError
    ) throws {
        for (identity, paths) in pass.sharedLinkGroups {
            _ = try sealLinkGroup(
                LinkGroupCheck(identity: identity, paths: paths, journal: pass.journal, failure: failure),
                rootDescriptor: rootDescriptor
            )
        }
    }

    /// Proves that every recorded path of one shared inode names it, walked
    /// no-follow from the prefix root through the journal's directories, and
    /// that its link count equals the number of recorded paths, so it has no
    /// link anywhere else. Returns the change time of each link's directory.
    ///
    /// The links are walked twice. A directory whose change time is the same
    /// on both walks gained or lost no entry in between, and an inode whose
    /// change time is the same kept its link count, so when the first walk
    /// ended every recorded link was in place at once. A link moved between
    /// the two walks cannot pass as two. The inode's change time is compared
    /// only within one seal, never across an ownership change: changing the
    /// owner or mode updates it, so it would refuse our own change.
    private func sealLinkGroup(_ check: LinkGroupCheck, rootDescriptor: Int32) throws -> [timespec] {
        let first = try check.paths.map { try readLink($0, check, rootDescriptor: rootDescriptor) }
        let second = try check.paths.map { try readLink($0, check, rootDescriptor: rootDescriptor) }
        guard zip(first, second).allSatisfy({
            sameInstant($0.directoryChange, $1.directoryChange)
                && sameInstant($0.inodeChange, $1.inodeChange)
        }) else {
            throw check.failure
        }
        return second.map(\.directoryChange)
    }

    private func readLink(
        _ path: String,
        _ check: LinkGroupCheck,
        rootDescriptor: Int32
    ) throws -> LinkReading {
        guard let components = try? relativeComponents(for: path), !components.isEmpty else {
            throw check.failure
        }
        try? inspectionProbe?(.verifyingHardLink(path))
        return try withParentDescriptor(
            rootDescriptor: rootDescriptor,
            components: components,
            journal: check.journal,
            failure: check.failure
        ) { parentDescriptor, leaf in
            var directoryStatus = stat()
            var leafStatus = stat()
            guard fstat(parentDescriptor, &directoryStatus) == 0,
                  leaf.withCString({
                      fstatat(parentDescriptor, $0, &leafStatus, AT_SYMLINK_NOFOLLOW)
                  }) == 0,
                  stableIdentity(leafStatus) == check.identity,
                  fileKind(leafStatus) == .regularFile,
                  Int(leafStatus.st_nlink) == check.paths.count
            else {
                throw check.failure
            }
            return LinkReading(
                directoryChange: directoryStatus.st_ctimespec,
                inodeChange: leafStatus.st_ctimespec
            )
        }
    }

    private func journalIndex(
        _ snapshot: HomebrewOwnershipSnapshot,
        rootStatus: stat
    ) throws -> [Data: HomebrewOwnershipEntry] {
        guard !snapshot.entries.isEmpty else { throw HomebrewOwnershipMigrationError.preflightFailed }
        var journal: [Data: HomebrewOwnershipEntry] = [:]
        for entry in snapshot.entries {
            guard entry.path == prefixPath || entry.path.hasPrefix(prefixPath + "/"),
                  entry.stableIdentity != nil,
                  journal.updateValue(entry, forKey: entry.pathBytes) == nil
            else {
                throw HomebrewOwnershipMigrationError.preflightFailed
            }
        }
        guard let root = journal[Data(prefixPath.utf8)], root.stableIdentity == stableIdentity(rootStatus) else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        return journal
    }

    private func update(
        entry: HomebrewOwnershipEntry,
        rootDescriptor: Int32,
        pass: inout MutationPass,
        ownerID: uid_t,
        groupID: gid_t
    ) throws {
        let (linkGroup, alreadyChanged) = pass.links(for: entry)
        let components = try relativeComponents(for: entry.path)
        if components.isEmpty {
            try verifyRoot(entry, descriptor: rootDescriptor)
            guard fchown(rootDescriptor, ownerID, groupID) == 0 else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            try verifyRoot(entry, descriptor: rootDescriptor, ownerID: ownerID, groupID: groupID)
            return
        }

        try withParentDescriptor(
            rootDescriptor: rootDescriptor,
            components: components,
            journal: pass.journal,
            failure: .applyFailed
        ) { parentDescriptor, leaf in
            var before = stat()
            guard leaf.withCString({ fstatat(parentDescriptor, $0, &before, AT_SYMLINK_NOFOLLOW) }) == 0,
                  stableIdentity(before) == entry.stableIdentity,
                  fileKind(before) == entry.kind
            else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            if entry.kind == .regularFile, !alreadyChanged {
                do {
                    try afterRegularFileValidation?(entry.path)
                } catch {
                    throw HomebrewOwnershipMigrationError.applyFailed
                }
            }
            let leafDescriptor = leaf.withCString {
                openat(parentDescriptor, $0, leafOpenFlags(for: entry.kind))
            }
            guard leafDescriptor >= 0 else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            defer { _ = close(leafDescriptor) }

            let setIDBits = mode_t(S_ISUID | S_ISGID)
            var opened = stat()
            guard fstat(leafDescriptor, &opened) == 0,
                  stableIdentity(opened) == entry.stableIdentity,
                  fileKind(opened) == entry.kind,
                  entry.kind != .regularFile || Int(opened.st_nlink) == linkGroup.count
            else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            let sharedInode = entry.kind == .regularFile && linkGroup.count > 1 ? entry.stableIdentity : nil
            if alreadyChanged {
                // This inode was re-owned through an earlier path in this pass.
                // Prove this path names it, in its target state, and change
                // nothing.
                guard opened.st_uid == ownerID,
                      opened.st_gid == groupID,
                      opened.st_mode & setIDBits == 0
                else {
                    throw HomebrewOwnershipMigrationError.applyFailed
                }
                return
            }
            // A shared inode is re-owned for every one of its links, so prove
            // again, as close to the change as possible, that each link is
            // still a recorded path inside the prefix.
            let groupCheck = sharedInode.map {
                LinkGroupCheck(identity: $0, paths: linkGroup, journal: pass.journal, failure: .applyFailed)
            }
            let sealedDirectories = try groupCheck.map { try sealLinkGroup($0, rootDescriptor: rootDescriptor) }
            if entry.kind == .regularFile, opened.st_mode & setIDBits != 0 {
                // Clear set-id on the same descriptor before the file changes owner.
                var cleared = stat()
                guard fchmod(leafDescriptor, opened.st_mode & 0o1777) == 0,
                      fstat(leafDescriptor, &cleared) == 0,
                      stableIdentity(cleared) == entry.stableIdentity,
                      cleared.st_mode & setIDBits == 0
                else {
                    throw HomebrewOwnershipMigrationError.applyFailed
                }
            }
            guard fchown(leafDescriptor, ownerID, groupID) == 0 else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            var after = stat()
            guard fstat(leafDescriptor, &after) == 0,
                  stableIdentity(after) == entry.stableIdentity,
                  after.st_uid == ownerID,
                  after.st_gid == groupID,
                  fileKind(after) == entry.kind,
                  entry.kind != .regularFile || after.st_mode & setIDBits == 0
            else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            guard let groupCheck, let sealedDirectories else { return }

            // A writer could still move a link out of the prefix between the
            // seal above and the change. Before migration that writer is the
            // user who owns the prefix; after it, during uninstall or a
            // rollback, it is the service account. So prove the group once
            // more, and require each link's directory to be unchanged since
            // the seal (our change touched only the inode). If the group no
            // longer holds, put the inode back as it was through the open
            // descriptor and fail closed. What remains is the interval
            // between the seal and this check. A link moved out of the prefix
            // in it is caught here, but names the new owner until it is put
            // back. A link added outside the prefix and removed again within
            // it touches no recorded directory and leaves the count as it was,
            // so it is not seen at all. Either needs a writer racing this pass
            // to the instant, and the inode it reaches is one that writer
            // could already link: the user's own file before migration, the
            // service account's during restore.
            try? inspectionProbe?(.changedSharedInode(entry.path))
            let resealed = try? sealLinkGroup(groupCheck, rootDescriptor: rootDescriptor)
            guard let resealed,
                  zip(sealedDirectories, resealed).allSatisfy({ sameInstant($0, $1) })
            else {
                try putBack(leafDescriptor, to: opened)
                throw HomebrewOwnershipMigrationError.applyFailed
            }
        }
    }

    /// Returns an inode to the owner, group and mode it had before this pass
    /// changed it, through the descriptor the change used.
    private func putBack(_ descriptor: Int32, to before: stat) throws {
        let permissionBits = mode_t(0o7777)
        var restored = stat()
        guard fchown(descriptor, before.st_uid, before.st_gid) == 0,
              fchmod(descriptor, before.st_mode & permissionBits) == 0,
              fstat(descriptor, &restored) == 0,
              stableIdentity(restored) == stableIdentity(before),
              restored.st_uid == before.st_uid,
              restored.st_gid == before.st_gid,
              restored.st_mode & permissionBits == before.st_mode & permissionBits
        else {
            throw HomebrewOwnershipMigrationError.rollbackFailed
        }
    }

    private func withParentDescriptor<Result>(
        rootDescriptor: Int32,
        components: [String],
        journal: [Data: HomebrewOwnershipEntry],
        failure: HomebrewOwnershipMigrationError,
        _ body: (Int32, String) throws -> Result
    ) throws -> Result {
        precondition(!components.isEmpty)
        var currentDescriptor = rootDescriptor
        var descriptorsToClose: [Int32] = []
        defer { descriptorsToClose.reversed().forEach { _ = close($0) } }
        var displayPath = prefixPath

        for component in components.dropLast() {
            displayPath += "/" + component
            guard let expected = journal[Data(displayPath.utf8)], expected.kind == .directory else {
                throw failure
            }
            var before = stat()
            guard component.withCString({ fstatat(currentDescriptor, $0, &before, AT_SYMLINK_NOFOLLOW) }) == 0,
                  stableIdentity(before) == expected.stableIdentity,
                  fileKind(before) == .directory
            else {
                throw failure
            }
            let childDescriptor = component.withCString {
                openat(
                    currentDescriptor,
                    $0,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RESOLVE_BENEATH
                )
            }
            guard childDescriptor >= 0 else {
                throw failure
            }
            descriptorsToClose.append(childDescriptor)
            var reopened = stat()
            guard fstat(childDescriptor, &reopened) == 0,
                  stableIdentity(reopened) == expected.stableIdentity
            else {
                throw failure
            }
            currentDescriptor = childDescriptor
        }
        return try body(currentDescriptor, components.last!)
    }

    private func verifyRoot(
        _ entry: HomebrewOwnershipEntry,
        descriptor: Int32,
        ownerID: uid_t? = nil,
        groupID: gid_t? = nil
    ) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              stableIdentity(status) == entry.stableIdentity,
              fileKind(status) == .directory,
              (ownerID == nil || status.st_uid == ownerID),
              (groupID == nil || status.st_gid == groupID)
        else {
            throw HomebrewOwnershipMigrationError.applyFailed
        }
    }

    private func relativeComponents(for path: String) throws -> [String] {
        guard path == prefixPath || path.hasPrefix(prefixPath + "/") else {
            throw HomebrewOwnershipMigrationError.applyFailed
        }
        let suffix = String(path.dropFirst(prefixPath.count))
        guard suffix.isEmpty || suffix.first == "/" else {
            throw HomebrewOwnershipMigrationError.applyFailed
        }
        let components = suffix.split(separator: "/").map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }) else {
            throw HomebrewOwnershipMigrationError.applyFailed
        }
        return components
    }

    private func serviceAccountIDs() throws -> (userID: uid_t, groupID: gid_t) {
        if let fixedAccountIDs { return fixedAccountIDs }
        guard let user = getpwnam(Self.serviceAccount), let group = getgrnam(Self.serviceAccount) else {
            throw HomebrewOwnershipMigrationError.applyFailed
        }
        guard user.pointee.pw_gid == group.pointee.gr_gid else {
            throw HomebrewOwnershipMigrationError.applyFailed
        }
        return (user.pointee.pw_uid, group.pointee.gr_gid)
    }

    private func leafOpenFlags(for kind: HomebrewOwnershipEntryKind) -> Int32 {
        switch kind {
        case .directory:
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RESOLVE_BENEATH
        case .regularFile:
            O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | O_RESOLVE_BENEATH
        case .symbolicLink:
            O_RDONLY | O_SYMLINK | O_CLOEXEC | O_RESOLVE_BENEATH
        case .other:
            preconditionFailure("special file types are rejected during inspection")
        }
    }

    private func directoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        withUnsafePointer(to: entry.pointee.d_name) { name in
            name.withMemoryRebound(to: CChar.self, capacity: 1) { String(validatingCString: $0) }
        }
    }

    private func fileKind(_ status: stat) -> HomebrewOwnershipEntryKind? {
        switch status.st_mode & S_IFMT {
        case S_IFDIR:
            .directory
        case S_IFREG:
            .regularFile
        case S_IFLNK:
            // A link itself is safe to ownership-change with fchownat's
            // no-follow flag; it is never opened or recursed into.
            .symbolicLink
        default:
            nil
        }
    }

    private func probe(_ step: HomebrewOwnershipInspectionProbe) throws {
        do {
            try inspectionProbe?(step)
        } catch {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
    }

    private func sameInstant(_ left: timespec, _ right: timespec) -> Bool {
        left.tv_sec == right.tv_sec && left.tv_nsec == right.tv_nsec
    }

    private func stableIdentity(_ status: stat) -> HomebrewOwnershipStableIdentity {
        HomebrewOwnershipStableIdentity(
            deviceID: UInt64(status.st_dev),
            inode: UInt64(status.st_ino)
        )
    }

    private func ownerName(_ identifier: uid_t) -> String? {
        guard let record = getpwuid(identifier) else { return nil }
        return String(validatingCString: record.pointee.pw_name)
    }

    private func groupName(_ identifier: gid_t) -> String? {
        guard let record = getgrgid(identifier) else { return nil }
        return String(validatingCString: record.pointee.gr_name)
    }
}
