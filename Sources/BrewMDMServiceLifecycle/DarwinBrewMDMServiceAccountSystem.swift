import Darwin
import Foundation
import OpenDirectory

/// Allocates local account identifiers while excluding the unsigned views of
/// OpenDirectory's negative sentinel identities (for example `nobody`).
package enum BrewMDMServiceIdentifierAllocator {
    package static func allocate(
        userIDs: [uid_t],
        groupIDs: [gid_t]
    ) throws -> (userID: uid_t, groupID: gid_t) {
        guard let maximumUserID = largestLocalIdentifier(userIDs),
              let maximumGroupID = largestLocalIdentifier(groupIDs),
              maximumUserID < UInt32(Int32.max),
              maximumGroupID < UInt32(Int32.max)
        else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        return (maximumUserID + 1, maximumGroupID + 1)
    }

    private static func largestLocalIdentifier(_ values: [UInt32]) -> UInt32? {
        values.lazy.filter { Int32(bitPattern: $0) >= 0 }.max()
    }
}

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

/// Runs the fixed service-account creation transaction and its rollback.
///
/// The home-directory operation is kept separate so its creation can be
/// recorded before later ownership or validation work runs.
package enum BrewMDMServiceAccountCreation {
    package static func perform(
        createRecords: (_ registerRollback: (@escaping () -> Void) -> Void) throws -> Void,
        createHomeDirectory: (_ createdHomeDirectory: inout Bool) throws -> Void,
        removeHomeDirectory: () -> Void,
        verify: () throws -> Void
    ) throws {
        var recordRollbacks: [() -> Void] = []
        var createdHomeDirectory = false
        do {
            try createRecords { recordRollbacks.append($0) }
            try createHomeDirectory(&createdHomeDirectory)
            try verify()
        } catch {
            if createdHomeDirectory {
                removeHomeDirectory()
            }
            for rollback in recordRollbacks.reversed() {
                rollback()
            }
            throw error
        }
    }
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

    package static func removeIfExact(
        parentDescriptor: Int32,
        expectedUserID: uid_t,
        expectedGroupID: gid_t
    ) throws {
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

        try removeOwnedContents(
            directoryDescriptor: descriptor,
            expectedDevice: status.st_dev,
            userID: expectedUserID,
            groupID: expectedGroupID
        )
        try removeOpenedEntry(
            parentDescriptor: parentDescriptor,
            name: name,
            openedDescriptor: descriptor,
            expectedStatus: status,
            directory: true,
            userID: expectedUserID,
            groupID: expectedGroupID
        )
    }

    private static func removeOwnedContents(
        directoryDescriptor: Int32,
        expectedDevice: dev_t,
        userID: uid_t,
        groupID: gid_t
    ) throws {
        for childName in try directoryEntryNames(directoryDescriptor) {
            var childStatus = stat()
            guard childName.withCString({
                fstatat(directoryDescriptor, $0, &childStatus, AT_SYMLINK_NOFOLLOW)
            }) == 0,
                childStatus.st_dev == expectedDevice,
                childStatus.st_uid == userID,
                childStatus.st_gid == groupID
            else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }

            let kind = childStatus.st_mode & S_IFMT
            let isDirectory = kind == S_IFDIR
            guard isDirectory || kind == S_IFREG else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            let childDescriptor = childName.withCString {
                openat(
                    directoryDescriptor,
                    $0,
                    O_RDONLY | (isDirectory ? O_DIRECTORY : O_NONBLOCK)
                        | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH
                )
            }
            guard childDescriptor >= 0 else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            defer { _ = close(childDescriptor) }

            var openedStatus = stat()
            guard fstat(childDescriptor, &openedStatus) == 0,
                  stableIdentity(openedStatus) == stableIdentity(childStatus),
                  openedStatus.st_dev == expectedDevice,
                  openedStatus.st_uid == userID,
                  openedStatus.st_gid == groupID,
                  (openedStatus.st_mode & S_IFMT) == kind
            else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            if isDirectory {
                try removeOwnedContents(
                    directoryDescriptor: childDescriptor,
                    expectedDevice: expectedDevice,
                    userID: userID,
                    groupID: groupID
                )
            }
            try removeOpenedEntry(
                parentDescriptor: directoryDescriptor,
                name: childName,
                openedDescriptor: childDescriptor,
                expectedStatus: openedStatus,
                directory: isDirectory,
                userID: userID,
                groupID: groupID
            )
        }
    }

    private static func removeOpenedEntry(
        parentDescriptor: Int32,
        name: String,
        openedDescriptor: Int32,
        expectedStatus: stat,
        directory: Bool,
        userID: uid_t,
        groupID: gid_t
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
            && quarantinedStatus.st_uid == userID
            && quarantinedStatus.st_gid == groupID
            && (quarantinedStatus.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG)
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
            unlinkat(parentDescriptor, $0, directory ? AT_REMOVEDIR : 0)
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

    private static func directoryEntryNames(_ descriptor: Int32) throws -> [String] {
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = close(duplicate) }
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
}

/// macOS implementation of the closed fixed-account boundary.
///
/// It intentionally uses OpenDirectory rather than a shell or a generic
/// subprocess runner. Creation is fail-closed and removes only records it
/// created if a later fixed-contract step fails.
package final class DarwinBrewMDMServiceAccountSystem: BrewMDMServiceAccountSystem, @unchecked Sendable {
    private static let accountName = "brewmdm"
    private static let homeDirectory = "/var/db/brewmdm"
    private static let shell = "/usr/bin/false"

    private let node: ODNode

    package init() throws {
        node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
    }

    package func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState {
        let group = getgrnam(Self.accountName)
        let user = getpwnam(Self.accountName)

        switch (group, user) {
        case (nil, nil):
            return .absent
        case let (.some(group), .some(user)):
            return isExact(group: group, user: user) ? .exact : .conflicting
        case (.some, nil), (nil, .some):
            return .conflicting
        }
    }

    package func createBrewMDMServiceAccount() throws {
        guard try inspectBrewMDMServiceAccount() == .absent else {
            throw BrewMDMServiceAccountLifecycleError.conflictingAccount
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
            removeHomeDirectory: { _ = rmdir(Self.homeDirectory) },
            verify: {
                guard try inspectBrewMDMServiceAccount() == .exact else {
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                }
            }
        )
    }

    package func removeBrewMDMServiceAccountIfExact() throws {
        switch try inspectBrewMDMServiceAccount() {
        case .absent:
            guard try serviceDirectoryRecordsAreAbsent(), homeDirectoryIsAbsent() else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            return
        case .conflicting:
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        case .exact:
            break
        }
        guard let user = getpwnam(Self.accountName),
              let group = getgrnam(Self.accountName)
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }

        try removeExactHomeDirectory(userID: user.pointee.pw_uid, groupID: group.pointee.gr_gid)
        let userRecord = try node.record(withRecordType: kODRecordTypeUsers, name: Self.accountName, attributes: nil)
        let groupRecord = try node.record(withRecordType: kODRecordTypeGroups, name: Self.accountName, attributes: nil)
        try userRecord.delete()
        try groupRecord.delete()
        guard try serviceDirectoryRecordsAreAbsent(), homeDirectoryIsAbsent() else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }

    private func serviceDirectoryRecordsAreAbsent() throws -> Bool {
        try directoryRecordIsAbsent(recordType: kODRecordTypeUsers)
            && directoryRecordIsAbsent(recordType: kODRecordTypeGroups)
    }

    private func directoryRecordIsAbsent(recordType: String) throws -> Bool {
        let query = try ODQuery(
            node: node,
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

    private func isExact(group: UnsafeMutablePointer<group>, user: UnsafeMutablePointer<passwd>) -> Bool {
        guard String(cString: group.pointee.gr_name) == Self.accountName
            && String(cString: user.pointee.pw_name) == Self.accountName
            && user.pointee.pw_gid == group.pointee.gr_gid
            && String(cString: user.pointee.pw_dir) == Self.homeDirectory
            && String(cString: user.pointee.pw_shell) == Self.shell
        else { return false }
        return (try? exactDirectoryAttributes()) ?? false
            && hasExactHomeDirectory(userID: user.pointee.pw_uid, groupID: group.pointee.gr_gid)
    }

    private func exactDirectoryAttributes() throws -> Bool {
        let record = try node.record(withRecordType: kODRecordTypeUsers, name: Self.accountName, attributes: nil)
        let hidden = try record.values(forAttribute: "dsAttrTypeNative:IsHidden")
        let authorities = try record.values(forAttribute: kODAttributeTypeAuthenticationAuthority)
        return hidden.count == 1
            && (hidden.first as? String) == "1"
            && authorities.contains { ($0 as? String) == ";DisabledUser;" }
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
        createdHomeDirectory: inout Bool
    ) throws {
        var status = stat()
        if lstat(Self.homeDirectory, &status) == 0 {
            throw BrewMDMServiceAccountLifecycleError.conflictingAccount
        }
        guard errno == ENOENT else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        guard mkdir(Self.homeDirectory, S_IRWXU) == 0 else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        createdHomeDirectory = true
        guard lchown(Self.homeDirectory, userID, groupID) == 0,
              lstat(Self.homeDirectory, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == userID,
              status.st_gid == groupID,
              (status.st_mode & S_IRWXU) == S_IRWXU
        else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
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
}
