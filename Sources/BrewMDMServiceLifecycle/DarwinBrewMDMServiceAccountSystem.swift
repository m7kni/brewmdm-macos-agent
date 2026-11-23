import Darwin
import Foundation
import OpenDirectory

/// Builds the fixed record attributes using the array-valued contract required
/// by OpenDirectory's dynamically typed record-creation API.
package enum BrewMDMServiceDirectoryRecordAttributes {
    package static func group(groupID: gid_t) -> [AnyHashable: Any] {
        [
            kODAttributeTypeFullName: ["BrewMDM Service"],
            kODAttributeTypePrimaryGroupID: [String(groupID)],
        ]
    }

    package static func user(userID: uid_t, groupID: gid_t) -> [AnyHashable: Any] {
        [
            kODAttributeTypeFullName: ["BrewMDM Service"],
            kODAttributeTypeNFSHomeDirectory: ["/var/db/brewmdm"],
            kODAttributeTypePrimaryGroupID: [String(groupID)],
            kODAttributeTypeUniqueID: [String(userID)],
            kODAttributeTypeUserShell: ["/usr/bin/false"],
            kODAttributeTypeAuthenticationAuthority: [";DisabledUser;"],
        ]
    }
}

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

/// Exact identity captured immediately after the fixed service home is
/// created. It binds creation rollback to that inode and to only the known
/// pre- and post-ownership states.
package struct BrewMDMServiceHomeDirectoryCreationIdentity: Equatable, Sendable {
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
                (createdStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
            else {
                _ = name.withCString { unlinkat(parentDescriptor, $0, AT_REMOVEDIR) }
                throw BrewMDMServiceAccountLifecycleError.creationFailed
            }
        }
        let identity = BrewMDMServiceHomeDirectoryCreationIdentity(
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

    package static func removeCreatedIfExact(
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
        try removeOpenedEntry(
            parentDescriptor: parentDescriptor,
            name: name,
            openedDescriptor: descriptor,
            expectedStatus: status,
            expectedKind: S_IFDIR,
            expectedUserID: status.st_uid,
            expectedGroupID: status.st_gid
        )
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
            guard !entryName.isEmpty, !entryName.contains("/") else {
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

/// macOS implementation of the closed fixed-account boundary.
///
/// It intentionally uses OpenDirectory rather than a shell or a generic
/// subprocess runner. Creation is fail-closed and removes only records it
/// created if a later fixed-contract step fails.
package final class DarwinBrewMDMServiceAccountSystem: BrewMDMServiceAccountSystem, @unchecked Sendable {
    private static let accountName = "brewmdm"
    private static let fullName = "BrewMDM Service"
    private static let homeDirectory = "/var/db/brewmdm"
    private static let shell = "/usr/bin/false"
    private static let hiddenAttribute = "dsAttrTypeNative:IsHidden"
    private static let disabledAuthenticationAuthority = ";DisabledUser;"
    // OpenDirectory on macOS 26 can retain a deleted local record in fresh
    // nodes for substantially longer than the historical 500 ms window.
    // Keep the wait bounded, but allow up to 60 seconds for POSIX and a fresh
    // OpenDirectory node to agree before failing closed.
    private static let deletionReadbackMaximumAttempts = 241
    private static let deletionReadbackPauseSeconds = 0.25

    private let node: ODNode

    package init() throws {
        node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
    }

    package func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState {
        try BrewMDMServiceAccountInspection.state(
            removalState: removalState(),
            isInterruptedCreation: { try self.isInterruptedCreation() }
        )
    }

    /// The records an interrupted creation can leave beside its home: none
    /// (a failed rollback removed them) or the complete exact pair.
    private enum InterruptedCreationRecords {
        case absent
        case exact(userID: uid_t, groupID: gid_t)
    }

    private func interruptedCreationRecords() throws -> InterruptedCreationRecords? {
        switch (posixGroupSnapshot(), posixUserSnapshot()) {
        case (nil, nil):
            return try serviceDirectoryRecordsAreAbsent() ? .absent : nil
        case let (.some(group), .some(user)):
            guard posixRecordsAreExact(group: group, user: user),
                  try exactGroupRecord(groupID: group.groupID) != nil,
                  try exactUserRecord(userID: user.userID, groupID: group.groupID) != nil
            else { return nil }
            return .exact(userID: user.userID, groupID: group.groupID)
        default:
            return nil
        }
    }

    private func isInterruptedCreation() throws -> Bool {
        guard try interruptedCreationRecords() != nil else { return false }
        let parent = open("/private/var/db", O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return false }
        defer { _ = close(parent) }
        return BrewMDMServiceHomeDirectory.isInterruptedCreation(
            parentDescriptor: parent,
            creatorUserID: 0,
            creatorGroupID: 0
        )
    }

    package func createBrewMDMServiceAccount() throws {
        let initialState = try inspectBrewMDMServiceAccount()
        guard initialState == .absent || initialState == .interruptedCreation else {
            throw BrewMDMServiceAccountLifecycleError.conflictingAccount
        }
        if initialState == .interruptedCreation,
           case let .exact(userID, groupID)? = try interruptedCreationRecords() {
            // The records predate this run, so a failure leaves them and the
            // still-adoptable home in place for the next attempt.
            var adoptedHome: BrewMDMServiceHomeDirectoryCreationIdentity?
            try createHomeDirectory(userID: userID, groupID: groupID, createdHomeDirectory: &adoptedHome)
            guard try inspectBrewMDMServiceAccount() == .exact else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            return
        }
        let identifiers = try allocateIdentifiers()
        var userID: uid_t?
        var groupID: gid_t?
        try BrewMDMServiceAccountCreation.perform(
            createRecords: { registerRollback in
                let group = try node.createRecord(
                    withRecordType: kODRecordTypeGroups,
                    name: Self.accountName,
                    attributes: BrewMDMServiceDirectoryRecordAttributes.group(groupID: identifiers.groupID)
                )
                registerRollback { try? group.delete() }
                let user = try node.createRecord(
                    withRecordType: kODRecordTypeUsers,
                    name: Self.accountName,
                    attributes: BrewMDMServiceDirectoryRecordAttributes.user(
                        userID: identifiers.userID,
                        groupID: identifiers.groupID
                    )
                )
                registerRollback { try? user.delete() }
                try user.setValue("1", forAttribute: "dsAttrTypeNative:IsHidden")
                guard let groupEntry = getgrnam(Self.accountName),
                      groupEntry.pointee.gr_gid == identifiers.groupID,
                      let userEntry = getpwnam(Self.accountName)
                else {
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                }
                userID = userEntry.pointee.pw_uid
                groupID = groupEntry.pointee.gr_gid
            },
            createHomeDirectory: { createdHomeDirectory in
                guard let userID, let groupID else {
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                }
                try createHomeDirectory(
                    userID: userID,
                    groupID: groupID,
                    createdHomeDirectory: &createdHomeDirectory
                )
            },
            removeHomeDirectory: { createdHomeDirectory in
                try removeCreatedHomeDirectory(identity: createdHomeDirectory)
            },
            verify: {
                guard try inspectBrewMDMServiceAccount() == .exact else {
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                }
            }
        )
    }

    package func removeBrewMDMServiceAccountIfExact() throws {
        try BrewMDMServiceAccountRemoval.perform(
            inspectState: { try self.removalState() },
            removeHomeDirectory: { userID, groupID in
                try self.removeExactHomeDirectory(userID: userID, groupID: groupID)
            },
            removeUserRecord: { userID, groupID in
                try self.deleteExactUserRecord(userID: userID, groupID: groupID)
            },
            removeGroupRecord: { groupID in
                try self.deleteExactGroupRecord(groupID: groupID)
            },
            verifyAbsent: {
                guard try self.removalState() == .absent else {
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                }
            }
        )
    }

    private func serviceDirectoryRecordsAreAbsent() throws -> Bool {
        try directoryRecordIsAbsent(recordType: kODRecordTypeUsers)
            && directoryRecordIsAbsent(recordType: kODRecordTypeGroups)
    }

    private func directoryRecordIsAbsent(recordType: String) throws -> Bool {
        let readbackNode = try ODNode(
            session: ODSession.default(),
            type: ODNodeType(kODNodeTypeLocalNodes)
        )
        let query = try ODQuery(
            node: readbackNode,
            forRecordTypes: recordType,
            attribute: kODAttributeTypeRecordName,
            matchType: ODMatchType(kODMatchEqualTo),
            queryValues: Self.accountName,
            returnAttributes: kODAttributeTypeRecordName,
            maximumResults: 0
        )
        return try query.resultsAllowingPartial(false).isEmpty
    }

    private func homeDirectoryIsAbsent() -> Bool {
        var status = stat()
        if lstat(Self.homeDirectory, &status) == 0 { return false }
        return errno == ENOENT
    }

    private struct POSIXGroupSnapshot {
        let name: String
        let groupID: gid_t
    }

    private struct POSIXUserSnapshot {
        let name: String
        let userID: uid_t
        let groupID: gid_t
        let homeDirectory: String
        let shell: String
    }

    private func removalState() throws -> BrewMDMServiceAccountRemovalState {
        let group = posixGroupSnapshot()
        let user = posixUserSnapshot()

        switch (group, user) {
        case (nil, nil):
            guard try serviceDirectoryRecordsAreAbsent(), homeDirectoryIsAbsent() else {
                return .conflicting
            }
            return .absent
        case let (.some(group), .some(user)):
            guard posixRecordsAreExact(group: group, user: user),
                  try exactGroupRecord(groupID: group.groupID) != nil,
                  try exactUserRecord(userID: user.userID, groupID: group.groupID) != nil
            else {
                return .conflicting
            }
            if homeDirectoryIsAbsent() {
                return .exact(
                    userID: user.userID,
                    groupID: group.groupID,
                    homePresent: false
                )
            }
            guard hasExactHomeDirectory(userID: user.userID, groupID: group.groupID) else {
                return .conflicting
            }
            return .exact(
                userID: user.userID,
                groupID: group.groupID,
                homePresent: true
            )
        case let (.some(group), nil):
            guard try directoryRecordIsAbsent(recordType: kODRecordTypeUsers),
                  group.name == Self.accountName,
                  try exactGroupRecord(groupID: group.groupID) != nil,
                  homeDirectoryIsAbsent()
            else {
                return .conflicting
            }
            return .exactGroupOnly(groupID: group.groupID)
        case let (nil, .some(user)):
            guard try directoryRecordIsAbsent(recordType: kODRecordTypeGroups),
                  posixUserIsExact(user),
                  try exactUserRecord(userID: user.userID, groupID: user.groupID) != nil
            else {
                return .conflicting
            }
            if homeDirectoryIsAbsent() {
                return .exactUserOnly(
                    userID: user.userID,
                    groupID: user.groupID,
                    homePresent: false
                )
            }
            guard hasExactHomeDirectory(userID: user.userID, groupID: user.groupID) else {
                return .conflicting
            }
            return .exactUserOnly(
                userID: user.userID,
                groupID: user.groupID,
                homePresent: true
            )
        }
    }

    private func posixGroupSnapshot() -> POSIXGroupSnapshot? {
        guard let group = getgrnam(Self.accountName) else { return nil }
        return POSIXGroupSnapshot(
            name: String(cString: group.pointee.gr_name),
            groupID: group.pointee.gr_gid
        )
    }

    private func posixUserSnapshot() -> POSIXUserSnapshot? {
        guard let user = getpwnam(Self.accountName) else { return nil }
        return POSIXUserSnapshot(
            name: String(cString: user.pointee.pw_name),
            userID: user.pointee.pw_uid,
            groupID: user.pointee.pw_gid,
            homeDirectory: String(cString: user.pointee.pw_dir),
            shell: String(cString: user.pointee.pw_shell)
        )
    }

    private func posixRecordsAreExact(
        group: POSIXGroupSnapshot,
        user: POSIXUserSnapshot
    ) -> Bool {
        group.name == Self.accountName
            && posixUserIsExact(user)
            && user.groupID == group.groupID
    }

    private func posixUserIsExact(_ user: POSIXUserSnapshot) -> Bool {
        user.name == Self.accountName
            && user.homeDirectory == Self.homeDirectory
            && user.shell == Self.shell
    }

    private func exactGroupRecord(groupID: gid_t) throws -> ODRecord? {
        let record = try node.record(
            withRecordType: kODRecordTypeGroups,
            name: Self.accountName,
            attributes: [
                kODAttributeTypeRecordName,
                kODAttributeTypeFullName,
                kODAttributeTypePrimaryGroupID,
            ]
        )
        guard try hasExactValue(
            Self.accountName,
            forAttribute: kODAttributeTypeRecordName,
            in: record
        ), try hasExactValue(
            Self.fullName,
            forAttribute: kODAttributeTypeFullName,
            in: record
        ), try hasExactValue(
            String(groupID),
            forAttribute: kODAttributeTypePrimaryGroupID,
            in: record
        ) else {
            return nil
        }
        return record
    }

    private func exactUserRecord(userID: uid_t, groupID: gid_t) throws -> ODRecord? {
        let record = try node.record(
            withRecordType: kODRecordTypeUsers,
            name: Self.accountName,
            attributes: [
                kODAttributeTypeRecordName,
                kODAttributeTypeFullName,
                kODAttributeTypeNFSHomeDirectory,
                kODAttributeTypePrimaryGroupID,
                kODAttributeTypeUniqueID,
                kODAttributeTypeUserShell,
                kODAttributeTypeAuthenticationAuthority,
                Self.hiddenAttribute,
            ]
        )
        let expectedValues = [
            (kODAttributeTypeRecordName, Self.accountName),
            (kODAttributeTypeFullName, Self.fullName),
            (kODAttributeTypeNFSHomeDirectory, Self.homeDirectory),
            (kODAttributeTypePrimaryGroupID, String(groupID)),
            (kODAttributeTypeUniqueID, String(userID)),
            (kODAttributeTypeUserShell, Self.shell),
            (kODAttributeTypeAuthenticationAuthority, Self.disabledAuthenticationAuthority),
            (Self.hiddenAttribute, "1"),
        ]
        for (attribute, expectedValue) in expectedValues {
            guard try hasExactValue(
                expectedValue,
                forAttribute: attribute,
                in: record
            ) else {
                return nil
            }
        }
        return record
    }

    private func hasExactValue(
        _ expectedValue: String,
        forAttribute attribute: String,
        in record: ODRecord
    ) throws -> Bool {
        let values = try record.values(forAttribute: attribute)
        return values.count == 1 && (values.first as? String) == expectedValue
    }

    private func deleteExactUserRecord(userID: uid_t, groupID: gid_t) throws {
        guard let user = posixUserSnapshot(),
              user.userID == userID,
              user.groupID == groupID,
              posixUserIsExact(user),
              let userRecord = try exactUserRecord(userID: userID, groupID: groupID)
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        if let group = posixGroupSnapshot() {
            guard group.groupID == groupID,
                  posixRecordsAreExact(group: group, user: user),
                  try exactGroupRecord(groupID: groupID) != nil
            else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
        } else if try !directoryRecordIsAbsent(recordType: kODRecordTypeGroups) {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        try userRecord.delete()
        try waitForDeletedRecordAbsence(
            recordType: kODRecordTypeUsers,
            posixRecordIsAbsent: { self.posixUserSnapshot() == nil }
        )
    }

    private func deleteExactGroupRecord(groupID: gid_t) throws {
        guard posixUserSnapshot() == nil,
              try directoryRecordIsAbsent(recordType: kODRecordTypeUsers),
              let group = posixGroupSnapshot(),
              group.name == Self.accountName,
              group.groupID == groupID,
              let groupRecord = try exactGroupRecord(groupID: groupID)
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        try groupRecord.delete()
        try waitForDeletedRecordAbsence(
            recordType: kODRecordTypeGroups,
            posixRecordIsAbsent: { self.posixGroupSnapshot() == nil }
        )
    }

    private func waitForDeletedRecordAbsence(
        recordType: String,
        posixRecordIsAbsent: () -> Bool
    ) throws {
        try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
            maximumAttempts: Self.deletionReadbackMaximumAttempts,
            pause: {
                Thread.sleep(forTimeInterval: Self.deletionReadbackPauseSeconds)
            },
            isAbsent: {
                guard posixRecordIsAbsent() else { return false }
                return try self.directoryRecordIsAbsent(recordType: recordType)
            }
        )
    }

    private func allocateIdentifiers() throws -> (userID: uid_t, groupID: gid_t) {
        setpwent()
        defer { endpwent() }
        var userIDs: [uid_t] = []
        while let entry = getpwent() { userIDs.append(entry.pointee.pw_uid) }
        setgrent()
        defer { endgrent() }
        var groupIDs: [gid_t] = []
        while let entry = getgrent() { groupIDs.append(entry.pointee.gr_gid) }
        return try BrewMDMServiceIdentifierAllocator.allocate(userIDs: userIDs, groupIDs: groupIDs)
    }

    private func createHomeDirectory(
        userID: uid_t,
        groupID: gid_t,
        createdHomeDirectory: inout BrewMDMServiceHomeDirectoryCreationIdentity?
    ) throws {
        let parent = open(
            "/private/var/db",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard parent >= 0 else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        defer { _ = close(parent) }
        try BrewMDMServiceHomeDirectory.create(
            parentDescriptor: parent,
            intendedUserID: userID,
            intendedGroupID: groupID,
            createdIdentity: &createdHomeDirectory
        )
    }

    private func hasExactHomeDirectory(userID: uid_t, groupID: gid_t) -> Bool {
        let parent = open("/private/var/db", O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return false }
        defer { _ = close(parent) }
        return BrewMDMServiceHomeDirectory.isExact(
            parentDescriptor: parent,
            expectedUserID: userID,
            expectedGroupID: groupID
        )
    }

    private func removeExactHomeDirectory(userID: uid_t, groupID: gid_t) throws {
        let parent = open("/private/var/db", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        defer { _ = close(parent) }
        try BrewMDMServiceHomeDirectory.removeIfExact(
            parentDescriptor: parent,
            expectedUserID: userID,
            expectedGroupID: groupID
        )
    }

    private func removeCreatedHomeDirectory(
        identity: BrewMDMServiceHomeDirectoryCreationIdentity
    ) throws {
        let parent = open(
            "/private/var/db",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard parent >= 0 else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        defer { _ = close(parent) }
        try BrewMDMServiceHomeDirectory.removeCreatedIfExact(
            parentDescriptor: parent,
            identity: identity
        )
    }
}
