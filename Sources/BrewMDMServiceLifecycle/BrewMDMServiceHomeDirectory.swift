import Darwin
import Foundation

package struct BrewMDMServiceHomeDirectoryRemovalLimits: Equatable, Sendable {
    package let maximumTraversalDepth: Int
    package let maximumTraversalEntries: Int

    package init(maximumTraversalDepth: Int, maximumTraversalEntries: Int) {
        self.maximumTraversalDepth = maximumTraversalDepth
        self.maximumTraversalEntries = maximumTraversalEntries
    }

    package static let production = Self(
        maximumTraversalDepth: 128,
        maximumTraversalEntries: 1_000_000
    )
}

/// The fixed home as observed immediately after mkdir or before adoption.
/// Rollback is bound to its inode and the known ownership states.
package struct BrewMDMServiceHomeDirectoryCreationIdentity: Equatable, Sendable {
    let wasCreated: Bool
    fileprivate let deviceID: dev_t
    fileprivate let inode: ino_t
    fileprivate let initialUserID: uid_t
    fileprivate let initialGroupID: gid_t
    fileprivate let intendedUserID: uid_t
    fileprivate let intendedGroupID: gid_t
}

/// Descriptor-relative verifier for the one fixed service home directory.
///
/// The caller supplies only an already-open parent descriptor; the child name
/// is deliberately fixed so this cannot become a general filesystem API.
package enum BrewMDMServiceHomeDirectory {
    private static let name = "brewmdm"

    package static func isExact(
        parentDescriptor: Int32,
        expectedUserID: uid_t,
        expectedGroupID: gid_t
    ) -> Bool {
        let descriptor = openat(
            parentDescriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }

        var status = stat()
        return fstat(descriptor, &status) == 0
            && (status.st_mode & S_IFMT) == S_IFDIR
            && status.st_uid == expectedUserID
            && status.st_gid == expectedGroupID
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
    }

    /// True only when the fixed name holds what a creator that died before
    /// its ownership change leaves: a real, empty, mode 0700 directory still
    /// owned by that creator.
    package static func isInterruptedCreation(
        parentDescriptor: Int32,
        creatorUserID: uid_t,
        creatorGroupID: gid_t
    ) -> Bool {
        var status = stat()
        guard name.withCString({
            fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }) == 0 else { return false }
        let creator = (userID: creatorUserID, groupID: creatorGroupID)
        return isAdoptableInterruptedCreation(
            parentDescriptor: parentDescriptor,
            status: status,
            caller: creator,
            intended: creator
        )
    }

    package static func create(
        parentDescriptor: Int32,
        intendedUserID: uid_t,
        intendedGroupID: gid_t,
        createdIdentity: inout BrewMDMServiceHomeDirectoryCreationIdentity?,
        callerUserID: uid_t = geteuid(),
        callerGroupID: gid_t = getegid(),
        changeOwner: (Int32, uid_t, gid_t) -> Int32 = { fchown($0, $1, $2) }
    ) throws {
        guard createdIdentity == nil else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        var existingStatus = stat()
        var createdStatus = stat()
        var adoptingInterruptedCreation = false
        if name.withCString({
            fstatat(parentDescriptor, $0, &existingStatus, AT_SYMLINK_NOFOLLOW)
        }) == 0 {
            // A creator that died between mkdirat and the ownership change
            // leaves an empty private directory owned by the creating
            // identity. That one shape is adopted; any other entry is
            // somebody else's custody and stays refused.
            guard isAdoptableInterruptedCreation(
                parentDescriptor: parentDescriptor,
                status: existingStatus,
                caller: (userID: callerUserID, groupID: callerGroupID),
                intended: (userID: intendedUserID, groupID: intendedGroupID)
            ) else {
                throw BrewMDMServiceAccountLifecycleError.conflictingAccount
            }
            createdStatus = existingStatus
            adoptingInterruptedCreation = true
        } else {
            guard errno == ENOENT,
                  name.withCString({ mkdirat(parentDescriptor, $0, S_IRWXU) }) == 0
            else {
                throw BrewMDMServiceAccountLifecycleError.creationFailed
            }

            guard name.withCString({
                fstatat(parentDescriptor, $0, &createdStatus, AT_SYMLINK_NOFOLLOW)
            }) == 0,
                (createdStatus.st_mode & S_IFMT) == S_IFDIR,
                createdStatus.st_uid == callerUserID,
                (createdStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
            else {
                // No verified inode to remove.
                throw BrewMDMServiceAccountLifecycleError.creationFailed
            }
        }
        let identity = BrewMDMServiceHomeDirectoryCreationIdentity(
            wasCreated: !adoptingInterruptedCreation,
            deviceID: createdStatus.st_dev,
            inode: createdStatus.st_ino,
            initialUserID: createdStatus.st_uid,
            initialGroupID: createdStatus.st_gid,
            intendedUserID: intendedUserID,
            intendedGroupID: intendedGroupID
        )
        createdIdentity = identity

        let descriptor = openat(
            parentDescriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        defer { _ = close(descriptor) }

        var openedStatus = stat()
        guard fstat(descriptor, &openedStatus) == 0,
              stableIdentity(openedStatus) == (identity.deviceID, identity.inode),
              openedStatus.st_uid == identity.initialUserID,
              openedStatus.st_gid == identity.initialGroupID,
              !adoptingInterruptedCreation || isEmptyDirectory(descriptor),
              changeOwner(descriptor, intendedUserID, intendedGroupID) == 0,
              fstat(descriptor, &openedStatus) == 0,
              stableIdentity(openedStatus) == (identity.deviceID, identity.inode),
              openedStatus.st_uid == intendedUserID,
              openedStatus.st_gid == intendedGroupID,
              (openedStatus.st_mode & S_IFMT) == S_IFDIR,
              (openedStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
    }

    /// True only for the directory an interrupted `create` leaves behind: a
    /// no-follow directory at the fixed name, exactly mode 0700, empty, and
    /// still owned by the creating identity (or already by the intended one).
    /// `mkdirat` gives the new directory the creator's user and, on Darwin,
    /// the parent's group, so both are accepted as the initial group.
    private static func isAdoptableInterruptedCreation(
        parentDescriptor: Int32,
        status: stat,
        caller: (userID: uid_t, groupID: gid_t),
        intended: (userID: uid_t, groupID: gid_t)
    ) -> Bool {
        var parentStatus = stat()
        let descriptor = openat(
            parentDescriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }

        var opened = stat()
        guard fstat(parentDescriptor, &parentStatus) == 0,
              fstat(descriptor, &opened) == 0,
              stableIdentity(opened) == stableIdentity(status),
              (opened.st_mode & S_IFMT) == S_IFDIR,
              (opened.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU,
              (opened.st_uid == caller.userID
                  && [caller.groupID, parentStatus.st_gid].contains(opened.st_gid))
                || (opened.st_uid == intended.userID && opened.st_gid == intended.groupID)
        else { return false }
        return isEmptyDirectory(descriptor)
    }

    private static func isEmptyDirectory(_ descriptor: Int32) -> Bool {
        (try? directoryEntryNames(
            descriptor,
            budget: TraversalBudget(maximumEntries: 0)
        ))?.isEmpty == true
    }

    package static func rollbackCreation(
        parentDescriptor: Int32,
        identity: BrewMDMServiceHomeDirectoryCreationIdentity
    ) throws {
        let descriptor = openat(
            parentDescriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        defer { _ = close(descriptor) }

        var status = stat()
        guard fstat(descriptor, &status) == 0,
              stableIdentity(status) == (identity.deviceID, identity.inode),
              (status.st_mode & S_IFMT) == S_IFDIR,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU,
              (status.st_uid == identity.initialUserID
                  && status.st_gid == identity.initialGroupID)
                || (status.st_uid == identity.intendedUserID
                  && status.st_gid == identity.intendedGroupID),
              try directoryEntryNames(
                  descriptor,
                  budget: TraversalBudget(maximumEntries: 0)
              ).isEmpty
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        if identity.wasCreated {
            try removeOpenedEntry(
                parentDescriptor: parentDescriptor,
                name: name,
                openedDescriptor: descriptor,
                expectedStatus: status,
                expectedKind: S_IFDIR,
                expectedUserID: status.st_uid,
                expectedGroupID: status.st_gid
            )
            return
        }

        // Restore the previous owner of this same inode, never remove an
        // adopted home. Check the name as well before giving up the records
        // the home was temporarily owned by.
        guard matchesCreationHome(
            parentDescriptor: parentDescriptor, identity: identity,
            userID: status.st_uid, groupID: status.st_gid
        ) else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        if status.st_uid == identity.initialUserID, status.st_gid == identity.initialGroupID { return }
        // Read contents again through the held descriptor after restoring
        // ownership. This is a snapshot, not a lock against other writers.
        guard fchown(descriptor, identity.initialUserID, identity.initialGroupID) == 0,
              isEmptyDirectory(descriptor),
              matchesCreationHome(
                  parentDescriptor: parentDescriptor, identity: identity,
                  userID: identity.initialUserID, groupID: identity.initialGroupID
              )
        else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
    }

    private static func matchesCreationHome(
        parentDescriptor: Int32,
        identity: BrewMDMServiceHomeDirectoryCreationIdentity,
        userID: uid_t,
        groupID: gid_t
    ) -> Bool {
        var status = stat()
        return name.withCString { fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW) } == 0
            && stableIdentity(status) == (identity.deviceID, identity.inode)
            && (status.st_mode & S_IFMT) == S_IFDIR
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
            && status.st_uid == userID
            && status.st_gid == groupID
    }

    package static func removeIfExact(
        parentDescriptor: Int32,
        expectedUserID: uid_t,
        expectedGroupID: gid_t,
        limits: BrewMDMServiceHomeDirectoryRemovalLimits = .production
    ) throws {
        guard limits.maximumTraversalDepth > 0,
              limits.maximumTraversalEntries >= 0
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        let descriptor = openat(
            parentDescriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        defer { _ = close(descriptor) }

        var status = stat()
        guard fstat(descriptor, &status) == 0,
              isOwnedDirectory(status, userID: expectedUserID, groupID: expectedGroupID),
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }

        try validateContents(
            directoryDescriptor: descriptor,
            expectedDevice: status.st_dev,
            depth: 0,
            limits: limits,
            budget: TraversalBudget(maximumEntries: limits.maximumTraversalEntries)
        )
        try removeContents(
            directoryDescriptor: descriptor,
            expectedDevice: status.st_dev,
            depth: 0,
            limits: limits,
            budget: TraversalBudget(maximumEntries: limits.maximumTraversalEntries)
        )
        try removeOpenedEntry(
            parentDescriptor: parentDescriptor,
            name: name,
            openedDescriptor: descriptor,
            expectedStatus: status,
            expectedKind: S_IFDIR,
            expectedUserID: expectedUserID,
            expectedGroupID: expectedGroupID
        )
    }

    private static func validateContents(
        directoryDescriptor: Int32,
        expectedDevice: dev_t,
        depth: Int,
        limits: BrewMDMServiceHomeDirectoryRemovalLimits,
        budget: TraversalBudget
    ) throws {
        guard depth < limits.maximumTraversalDepth else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        for childName in try directoryEntryNames(directoryDescriptor, budget: budget) {
            let child = try openChild(
                parentDescriptor: directoryDescriptor,
                name: childName,
                expectedDevice: expectedDevice
            )
            let childDescriptor = child.descriptor
            defer { _ = close(childDescriptor) }
            if child.kind == S_IFDIR {
                try validateContents(
                    directoryDescriptor: childDescriptor,
                    expectedDevice: expectedDevice,
                    depth: depth + 1,
                    limits: limits,
                    budget: budget
                )
            }
        }
    }

    private static func removeContents(
        directoryDescriptor: Int32,
        expectedDevice: dev_t,
        depth: Int,
        limits: BrewMDMServiceHomeDirectoryRemovalLimits,
        budget: TraversalBudget
    ) throws {
        guard depth < limits.maximumTraversalDepth else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        for childName in try directoryEntryNames(directoryDescriptor, budget: budget) {
            let child = try openChild(
                parentDescriptor: directoryDescriptor,
                name: childName,
                expectedDevice: expectedDevice
            )
            let childDescriptor = child.descriptor
            defer { _ = close(childDescriptor) }
            if child.kind == S_IFDIR {
                try removeContents(
                    directoryDescriptor: childDescriptor,
                    expectedDevice: expectedDevice,
                    depth: depth + 1,
                    limits: limits,
                    budget: budget
                )
            }
            try removeOpenedEntry(
                parentDescriptor: directoryDescriptor,
                name: childName,
                openedDescriptor: childDescriptor,
                expectedStatus: child.status,
                expectedKind: child.kind,
                expectedUserID: nil,
                expectedGroupID: nil
            )
        }
    }

    private static func openChild(
        parentDescriptor: Int32,
        name: String,
        expectedDevice: dev_t
    ) throws -> (descriptor: Int32, status: stat, kind: mode_t) {
        var status = stat()
        guard name.withCString({
            fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }) == 0,
            status.st_dev == expectedDevice
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }

        let kind = status.st_mode & S_IFMT
        let flags: Int32
        switch kind {
        case S_IFDIR:
            flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
        case S_IFREG:
            flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
        case S_IFLNK:
            flags = O_RDONLY | O_SYMLINK | O_CLOEXEC | O_RESOLVE_BENEATH
        default:
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        let descriptor = name.withCString { openat(parentDescriptor, $0, flags) }
        guard descriptor >= 0 else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }

        var openedStatus = stat()
        guard fstat(descriptor, &openedStatus) == 0,
              stableIdentity(openedStatus) == stableIdentity(status),
              openedStatus.st_dev == expectedDevice,
              (openedStatus.st_mode & S_IFMT) == kind
        else {
            _ = close(descriptor)
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        return (descriptor, openedStatus, kind)
    }

    private static func removeOpenedEntry(
        parentDescriptor: Int32,
        name: String,
        openedDescriptor: Int32,
        expectedStatus: stat,
        expectedKind: mode_t,
        expectedUserID: uid_t?,
        expectedGroupID: gid_t?
    ) throws {
        let quarantineName = ".brewmdm-removing-\(UUID().uuidString)"
        let renameFlags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        guard name.withCString({ source in
            quarantineName.withCString { destination in
                renameatx_np(parentDescriptor, source, parentDescriptor, destination, renameFlags)
            }
        }) == 0 else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }

        var quarantinedStatus = stat()
        let quarantineIsExact = quarantineName.withCString {
            fstatat(parentDescriptor, $0, &quarantinedStatus, AT_SYMLINK_NOFOLLOW)
        } == 0
            && stableIdentity(quarantinedStatus) == stableIdentity(expectedStatus)
            && (expectedUserID == nil || quarantinedStatus.st_uid == expectedUserID)
            && (expectedGroupID == nil || quarantinedStatus.st_gid == expectedGroupID)
            && (quarantinedStatus.st_mode & S_IFMT) == expectedKind
        guard quarantineIsExact else {
            try? restoreQuarantinedEntry(
                parentDescriptor: parentDescriptor,
                originalName: name,
                quarantineName: quarantineName,
                renameFlags: renameFlags
            )
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }

        let removed = quarantineName.withCString {
            unlinkat(parentDescriptor, $0, expectedKind == S_IFDIR ? AT_REMOVEDIR : 0)
        } == 0
        var openedReadback = stat()
        guard removed,
              fstat(openedDescriptor, &openedReadback) == 0,
              stableIdentity(openedReadback) == stableIdentity(expectedStatus),
              entryIsAbsent(parentDescriptor: parentDescriptor, name: quarantineName),
              entryIsAbsent(parentDescriptor: parentDescriptor, name: name)
        else {
            if !removed {
                try? restoreQuarantinedEntry(
                    parentDescriptor: parentDescriptor,
                    originalName: name,
                    quarantineName: quarantineName,
                    renameFlags: renameFlags
                )
            }
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }

    private static func restoreQuarantinedEntry(
        parentDescriptor: Int32,
        originalName: String,
        quarantineName: String,
        renameFlags: UInt32
    ) throws {
        guard quarantineName.withCString({ source in
            originalName.withCString { destination in
                renameatx_np(parentDescriptor, source, parentDescriptor, destination, renameFlags)
            }
        }) == 0 else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }

    private static func directoryEntryNames(
        _ descriptor: Int32,
        budget: TraversalBudget
    ) throws -> [String] {
        // `dup` shares a directory stream offset with the opened descriptor,
        // which would make the validation pass consume the removal pass.
        // Re-open `.` beneath the already-validated directory instead.
        let streamDescriptor = openat(
            descriptor,
            ".",
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
        )
        guard streamDescriptor >= 0, let directory = fdopendir(streamDescriptor) else {
            if streamDescriptor >= 0 { _ = close(streamDescriptor) }
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        defer { _ = closedir(directory) }

        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else {
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                }
                return names
            }
            guard let entryName = directoryEntryName(entry) else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            if entryName == "." || entryName == ".." { continue }
            guard !entryName.isEmpty, !entryName.utf8.contains(0x2F) else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            try budget.consume()
            names.append(entryName)
        }
    }

    private static func directoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        withUnsafePointer(to: entry.pointee.d_name) { name in
            name.withMemoryRebound(
                to: CChar.self,
                capacity: Int(entry.pointee.d_namlen) + 1
            ) { String(validatingCString: $0) }
        }
    }

    private static func entryIsAbsent(parentDescriptor: Int32, name: String) -> Bool {
        var status = stat()
        if name.withCString({ fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW) }) == 0 {
            return false
        }
        return errno == ENOENT
    }

    private static func isOwnedDirectory(_ status: stat, userID: uid_t, groupID: gid_t) -> Bool {
        (status.st_mode & S_IFMT) == S_IFDIR && status.st_uid == userID && status.st_gid == groupID
    }

    private static func stableIdentity(_ status: stat) -> (device: dev_t, inode: ino_t) {
        (status.st_dev, status.st_ino)
    }

    private final class TraversalBudget {
        private let maximumEntries: Int
        private var consumedEntries = 0

        init(maximumEntries: Int) {
            self.maximumEntries = maximumEntries
        }

        func consume() throws {
            guard consumedEntries < maximumEntries else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            consumedEntries += 1
        }
    }
}
