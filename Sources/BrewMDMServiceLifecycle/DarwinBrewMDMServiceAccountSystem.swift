import Darwin
import Foundation
import OpenDirectory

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

        let group = try node.createRecord(
            withRecordType: kODRecordTypeGroups,
            name: Self.accountName,
            attributes: [
                kODAttributeTypeFullName: Self.fullName,
                kODAttributeTypePrimaryGroupID: String(identifiers.groupID),
            ]
        )
        var createdUser: ODRecord?
        var createdHomeDirectory = false
        do {
            guard let groupEntry = getgrnam(Self.accountName),
                  groupEntry.pointee.gr_gid == identifiers.groupID
            else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            createdUser = try node.createRecord(
                withRecordType: kODRecordTypeUsers,
                name: Self.accountName,
                attributes: [
                    kODAttributeTypeFullName: Self.fullName,
                    kODAttributeTypeNFSHomeDirectory: Self.homeDirectory,
                    kODAttributeTypePrimaryGroupID: String(identifiers.groupID),
                    kODAttributeTypeUniqueID: String(identifiers.userID),
                    kODAttributeTypeUserShell: Self.shell,
                    kODAttributeTypeAuthenticationAuthority: [";DisabledUser;"],
                ]
            )
            try createdUser?.setValue("1", forAttribute: "dsAttrTypeNative:IsHidden")
            guard let userEntry = getpwnam(Self.accountName) else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            createdHomeDirectory = try createHomeDirectory(
                userID: userEntry.pointee.pw_uid,
                groupID: groupEntry.pointee.gr_gid
            )
            guard try inspectBrewMDMServiceAccount() == .exact else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
        } catch {
            if createdHomeDirectory {
                _ = rmdir(Self.homeDirectory)
            }
            try? createdUser?.delete()
            try? group.delete()
            throw error
        }
    }

    package func removeBrewMDMServiceAccountIfExact() throws {
        guard try inspectBrewMDMServiceAccount() == .exact,
              let user = getpwnam(Self.accountName),
              let group = getgrnam(Self.accountName)
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }

        try removeExactHomeDirectory(userID: user.pointee.pw_uid, groupID: group.pointee.gr_gid)
        let userRecord = try node.record(withRecordType: kODRecordTypeUsers, name: Self.accountName, attributes: nil)
        let groupRecord = try node.record(withRecordType: kODRecordTypeGroups, name: Self.accountName, attributes: nil)
        try userRecord.delete()
        try groupRecord.delete()
        guard getpwnam(Self.accountName) == nil, getgrnam(Self.accountName) == nil else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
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
        var maximumUserID: uid_t = 0
        while let entry = getpwent() { maximumUserID = max(maximumUserID, entry.pointee.pw_uid) }
        setgrent()
        defer { endgrent() }
        var maximumGroupID: gid_t = 0
        while let entry = getgrent() { maximumGroupID = max(maximumGroupID, entry.pointee.gr_gid) }
        guard maximumUserID < .max, maximumGroupID < .max else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        return (maximumUserID + 1, maximumGroupID + 1)
    }

    private func createHomeDirectory(userID: uid_t, groupID: gid_t) throws -> Bool {
        var status = stat()
        if lstat(Self.homeDirectory, &status) == 0 {
            throw BrewMDMServiceAccountLifecycleError.conflictingAccount
        }
        guard errno == ENOENT else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        guard mkdir(Self.homeDirectory, S_IRWXU) == 0,
              lchown(Self.homeDirectory, userID, groupID) == 0,
              lstat(Self.homeDirectory, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == userID,
              status.st_gid == groupID,
              (status.st_mode & S_IRWXU) == S_IRWXU
        else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        return true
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
        let home = openat(parent, "brewmdm", O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RESOLVE_BENEATH)
        guard home >= 0 else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        defer { _ = close(home) }
        var status = stat()
        guard fstat(home, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == userID,
              status.st_gid == groupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU,
              unlinkat(parent, "brewmdm", AT_REMOVEDIR) == 0
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }
}
