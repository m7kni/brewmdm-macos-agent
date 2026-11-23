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

/// Descriptor-relative implementation for the one fixed Homebrew prefix.
///
/// The only pathname passed to `open` is the fixed prefix root. Every child
/// operation uses an already-validated directory descriptor and a single
/// directory-entry name with no-follow semantics.
package final class DarwinHomebrewOwnershipMigrationSystem: HomebrewOwnershipMigrationSystem, @unchecked Sendable {
    private struct VolumeAttributes {
        var length: UInt32 = 0
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private static let fixedPrefixPath = "/opt/homebrew"
    private static let serviceAccount = "brewmdm"
    private static let maximumTraversalDepth = 128
    private static let maximumTraversalEntries = 1_000_000

    private let prefixPath: String
    private let fixedAccountIDs: (userID: uid_t, groupID: gid_t)?
    private let afterRegularFileValidation: (@Sendable (String) throws -> Void)?

    package init() {
        prefixPath = Self.fixedPrefixPath
        fixedAccountIDs = nil
        afterRegularFileValidation = nil
    }

    init(
        testPrefixPath: String,
        testUserID: uid_t,
        testGroupID: gid_t,
        afterRegularFileValidation: @escaping @Sendable (String) throws -> Void
    ) {
        prefixPath = testPrefixPath
        fixedAccountIDs = (testUserID, testGroupID)
        self.afterRegularFileValidation = afterRegularFileValidation
    }

    package func inspectHomebrewOwnership() throws -> HomebrewOwnershipSnapshot {
        try inspectBoundHomebrewOwnership().snapshot
    }

    package func inspectBoundHomebrewOwnership() throws -> HomebrewOwnershipInspection {
        try withOpenPrefix { rootDescriptor, rootStatus in
            let identity = try prefixIdentity(descriptor: rootDescriptor, status: rootStatus)
            var entries: [HomebrewOwnershipEntry] = []
            try appendEntry(
                path: prefixPath,
                status: rootStatus,
                expectedDevice: rootStatus.st_dev,
                into: &entries
            )
            try enumerate(
                directoryDescriptor: rootDescriptor,
                displayPath: prefixPath,
                expectedDevice: rootStatus.st_dev,
                depth: 0,
                into: &entries
            )
            return HomebrewOwnershipInspection(
                snapshot: HomebrewOwnershipSnapshot(entries: entries),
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
            let journal = try journalIndex(snapshot, rootStatus: rootStatus)
            for entry in snapshot.entries {
                try update(
                    entry: entry,
                    rootDescriptor: rootDescriptor,
                    journal: journal,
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
            let journal = try journalIndex(snapshot, rootStatus: rootStatus)
            for entry in snapshot.entries {
                guard let ownerID = entry.ownerID, let groupID = entry.groupID else {
                    throw HomebrewOwnershipMigrationError.rollbackFailed
                }
                try update(
                    entry: entry,
                    rootDescriptor: rootDescriptor,
                    journal: journal,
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
        into entries: inout [HomebrewOwnershipEntry]
    ) throws {
        guard depth < Self.maximumTraversalDepth else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }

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
            guard entries.count < Self.maximumTraversalEntries else {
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
                into: &entries
            )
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
                    into: &entries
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
        // A hard-linked regular file may be another owner's inode: refuse it
        // before any ownership change.
        guard kind != .regularFile || status.st_nlink == 1 else {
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

    private func journalIndex(
        _ snapshot: HomebrewOwnershipSnapshot,
        rootStatus: stat
    ) throws -> [String: HomebrewOwnershipEntry] {
        guard !snapshot.entries.isEmpty else { throw HomebrewOwnershipMigrationError.preflightFailed }
        var journal: [String: HomebrewOwnershipEntry] = [:]
        for entry in snapshot.entries {
            guard entry.path == prefixPath || entry.path.hasPrefix(prefixPath + "/"),
                  entry.stableIdentity != nil,
                  journal.updateValue(entry, forKey: entry.path) == nil
            else {
                throw HomebrewOwnershipMigrationError.preflightFailed
            }
        }
        guard let root = journal[prefixPath], root.stableIdentity == stableIdentity(rootStatus) else {
            throw HomebrewOwnershipMigrationError.preflightFailed
        }
        return journal
    }

    private func update(
        entry: HomebrewOwnershipEntry,
        rootDescriptor: Int32,
        journal: [String: HomebrewOwnershipEntry],
        ownerID: uid_t,
        groupID: gid_t
    ) throws {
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
            journal: journal
        ) { parentDescriptor, leaf in
            var before = stat()
            guard leaf.withCString({ fstatat(parentDescriptor, $0, &before, AT_SYMLINK_NOFOLLOW) }) == 0,
                  stableIdentity(before) == entry.stableIdentity,
                  fileKind(before) == entry.kind
            else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            if entry.kind == .regularFile {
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
                  entry.kind != .regularFile || opened.st_nlink == 1
            else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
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
        }
    }

    private func withParentDescriptor<Result>(
        rootDescriptor: Int32,
        components: [String],
        journal: [String: HomebrewOwnershipEntry],
        _ body: (Int32, String) throws -> Result
    ) throws -> Result {
        precondition(!components.isEmpty)
        var currentDescriptor = rootDescriptor
        var descriptorsToClose: [Int32] = []
        defer { descriptorsToClose.reversed().forEach { _ = close($0) } }
        var displayPath = prefixPath

        for component in components.dropLast() {
            displayPath += "/" + component
            guard let expected = journal[displayPath], expected.kind == .directory else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            var before = stat()
            guard component.withCString({ fstatat(currentDescriptor, $0, &before, AT_SYMLINK_NOFOLLOW) }) == 0,
                  stableIdentity(before) == expected.stableIdentity,
                  fileKind(before) == .directory
            else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            let childDescriptor = component.withCString {
                openat(
                    currentDescriptor,
                    $0,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RESOLVE_BENEATH
                )
            }
            guard childDescriptor >= 0 else {
                throw HomebrewOwnershipMigrationError.applyFailed
            }
            descriptorsToClose.append(childDescriptor)
            var reopened = stat()
            guard fstat(childDescriptor, &reopened) == 0,
                  stableIdentity(reopened) == expected.stableIdentity
            else {
                throw HomebrewOwnershipMigrationError.applyFailed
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
