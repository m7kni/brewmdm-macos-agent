import Darwin
import Foundation
import OpenDirectory

/// The fixed home written to the service account and checked on read-back.
enum BrewMDMServiceAccountHome {
    static let recordPath = "/var/db/brewmdm"

    static func matches(_ path: String) -> Bool {
        // Allow the fixed Darwin /var alias, not an arbitrary symlink or normalised path.
        path == recordPath || path == "/private/var/db/brewmdm"
    }

    static func matchesDirectoryValues(_ values: [Any]) -> Bool {
        guard values.count == 1, let path = values.first as? String else { return false }
        return matches(path)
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
            kODAttributeTypeNFSHomeDirectory: [BrewMDMServiceAccountHome.recordPath],
            kODAttributeTypePrimaryGroupID: [String(groupID)],
            kODAttributeTypeUniqueID: [String(userID)],
            kODAttributeTypeUserShell: ["/usr/bin/false"],
            kODAttributeTypeAuthenticationAuthority: [";DisabledUser;"],
        ]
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
    private static let shell = "/usr/bin/false"
    private static let hiddenAttribute = "dsAttrTypeNative:IsHidden"
    private static let disabledAuthenticationAuthority = ";DisabledUser;"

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
            guard Self.posixRecordsAreExact(group: group, user: user),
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

    package func createBrewMDMServiceAccount() throws -> BrewMDMServiceAccountCreationReceipt {
        let initialState = try inspectBrewMDMServiceAccount()
        switch initialState {
        case .absent:
            return try createAccountAndHome()
        case .interruptedCreation:
            guard let records = try interruptedCreationRecords() else {
                throw BrewMDMServiceAccountLifecycleError.conflictingAccount
            }
            switch records {
            case .absent: return try createAccountAndHome()
            case let .exact(userID, groupID): return try recoverHome(userID: userID, groupID: groupID)
            }
        case .exact, .teardownInProgress, .conflicting:
            throw BrewMDMServiceAccountLifecycleError.conflictingAccount
        }
    }

    private func recoverHome(userID: uid_t, groupID: gid_t) throws -> BrewMDMServiceAccountCreationReceipt {
        let home = try BrewMDMServiceAccountCreation.perform(
            createRecords: { _ in },
            createHomeDirectory: { identity in
                try createHomeDirectory(userID: userID, groupID: groupID, createdHomeDirectory: &identity)
            },
            rollbackHomeDirectory: { try rollbackHomeDirectory(identity: $0) },
            verify: { try verifyExactAccount() }
        )
        guard let home else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        return .recovered { try self.rollbackHomeDirectory(identity: home) }
    }

    private func createAccountAndHome() throws -> BrewMDMServiceAccountCreationReceipt {
        let identifiers = try allocateIdentifiers()
        var userGUID: UUID?
        var groupGUID: UUID?
        let home = try BrewMDMServiceAccountCreation.perform(
            createRecords: { registerRollback in
                let groupRecord = try node.createRecord(
                    withRecordType: kODRecordTypeGroups,
                    name: Self.accountName,
                    attributes: BrewMDMServiceDirectoryRecordAttributes.group(groupID: identifiers.groupID)
                )
                registerRollback { try? groupRecord.delete() }
                let userRecord = try node.createRecord(
                    withRecordType: kODRecordTypeUsers,
                    name: Self.accountName,
                    attributes: BrewMDMServiceDirectoryRecordAttributes.user(
                        userID: identifiers.userID,
                        groupID: identifiers.groupID
                    )
                )
                registerRollback { try? userRecord.delete() }
                try userRecord.setValue("1", forAttribute: "dsAttrTypeNative:IsHidden")
                guard let group = posixGroupSnapshot(), group.groupID == identifiers.groupID,
                      let user = posixUserSnapshot(), user.userID == identifiers.userID,
                      Self.posixRecordsAreExact(group: group, user: user)
                else {
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                }
                // Capture the GUIDs from the records returned by creation, not
                // from another lookup by name. Unknown GUIDs cannot authorise
                // late cleanup, even when the account itself reads back exact.
                userGUID = try? recordGUID(userRecord)
                groupGUID = try? recordGUID(groupRecord)
            },
            createHomeDirectory: { identity in
                try createHomeDirectory(
                    userID: identifiers.userID,
                    groupID: identifiers.groupID,
                    createdHomeDirectory: &identity
                )
            },
            rollbackHomeDirectory: { try rollbackHomeDirectory(identity: $0) },
            verify: { try verifyExactAccount() }
        )
        guard let home else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        let rollback = { [userGUID, groupGUID] in
            try self.rollbackCreatedAccount(
                userID: identifiers.userID, groupID: identifiers.groupID,
                userGUID: userGUID, groupGUID: groupGUID, home: home
            )
        }
        return home.wasCreated ? .fresh(rollback: rollback) : .recovered(rollback: rollback)
    }

    private func verifyExactAccount() throws {
        guard try inspectBrewMDMServiceAccount() == .exact else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }

    private func rollbackCreatedAccount(
        userID: uid_t,
        groupID: gid_t,
        userGUID: UUID?,
        groupGUID: UUID?,
        home: BrewMDMServiceHomeDirectoryCreationIdentity
    ) throws {
        guard let userGUID, let groupGUID,
              let group = posixGroupSnapshot(), group.groupID == groupID,
              let user = posixUserSnapshot(), user.userID == userID,
              Self.posixRecordsAreExact(group: group, user: user),
              let groupRecord = try exactGroupRecord(groupID: groupID),
              let userRecord = try exactUserRecord(userID: userID, groupID: groupID),
              try recordGUID(groupRecord) == groupGUID,
              try recordGUID(userRecord) == userGUID
        else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        try rollbackHomeDirectory(identity: home)
        // Creation rollback has its own GUID-bound sequence. Keep its
        // per-record readbacks independent of uninstall's whole-state proof.
        try deleteExactUserRecord(userID: userID, groupID: groupID, expectedGUID: userGUID)
        try waitForDeletedRecordAbsence(
            recordType: kODRecordTypeUsers,
            posixRecordIsAbsent: { self.posixUserSnapshot() == nil }
        )
        try deleteExactGroupRecord(groupID: groupID, expectedGUID: groupGUID)
        try waitForDeletedRecordAbsence(
            recordType: kODRecordTypeGroups,
            posixRecordIsAbsent: { self.posixGroupSnapshot() == nil }
        )
    }

    private func recordGUID(_ record: ODRecord) throws -> UUID? {
        let values = try record.values(forAttribute: kODAttributeTypeGUID)
        guard values.count == 1, let value = values.first as? String else { return nil }
        return UUID(uuidString: value)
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
                // Keep the independent record readback as well as the final
                // whole-state check. Both must agree within the same poll.
                guard self.posixUserSnapshot() == nil, self.posixGroupSnapshot() == nil,
                      try self.serviceDirectoryRecordsAreAbsent(),
                      try self.removalState() == .absent else {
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
        if lstat(BrewMDMServiceAccountHome.recordPath, &status) == 0 { return false }
        return errno == ENOENT
    }

    struct POSIXGroupSnapshot {
        let name: String
        let groupID: gid_t
    }

    struct POSIXUserSnapshot {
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
            return try Self.pairedRemovalState(
                group: group,
                user: user,
                groupRecordIsExact: { try exactGroupRecord(groupID: group.groupID) != nil },
                userRecordIsExact: { try exactUserRecord(userID: user.userID, groupID: group.groupID) != nil },
                homeDirectoryIsAbsent: { homeDirectoryIsAbsent() },
                hasExactHomeDirectory: { hasExactHomeDirectory(userID: user.userID, groupID: group.groupID) }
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
                  Self.posixUserIsExact(user),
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

    static func pairedRemovalState(
        group: POSIXGroupSnapshot,
        user: POSIXUserSnapshot,
        groupRecordIsExact: () throws -> Bool,
        userRecordIsExact: () throws -> Bool,
        homeDirectoryIsAbsent: () -> Bool,
        hasExactHomeDirectory: () -> Bool
    ) rethrows -> BrewMDMServiceAccountRemovalState {
        guard posixRecordsAreExact(group: group, user: user),
              try groupRecordIsExact(),
              try userRecordIsExact()
        else { return .conflicting }
        let homePresent = !homeDirectoryIsAbsent()
        guard !homePresent || hasExactHomeDirectory() else { return .conflicting }
        return .exact(userID: user.userID, groupID: group.groupID, homePresent: homePresent)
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

    private static func posixRecordsAreExact(
        group: POSIXGroupSnapshot,
        user: POSIXUserSnapshot
    ) -> Bool {
        group.name == Self.accountName
            && posixUserIsExact(user)
            && user.groupID == group.groupID
    }

    private static func posixUserIsExact(_ user: POSIXUserSnapshot) -> Bool {
        user.name == Self.accountName
            && BrewMDMServiceAccountHome.matches(user.homeDirectory)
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
                kODAttributeTypeGUID,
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
                kODAttributeTypeGUID,
            ]
        )
        guard BrewMDMServiceAccountHome.matchesDirectoryValues(
            try record.values(forAttribute: kODAttributeTypeNFSHomeDirectory)
        ) else { return nil }
        let expectedValues = [
            (kODAttributeTypeRecordName, Self.accountName),
            (kODAttributeTypeFullName, Self.fullName),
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

    private func deleteExactUserRecord(userID: uid_t, groupID: gid_t, expectedGUID: UUID? = nil) throws {
        guard let user = posixUserSnapshot(),
              user.userID == userID,
              user.groupID == groupID,
              Self.posixUserIsExact(user),
              let userRecord = try exactUserRecord(userID: userID, groupID: groupID)
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        if let group = posixGroupSnapshot() {
            guard group.groupID == groupID,
                  Self.posixRecordsAreExact(group: group, user: user),
                  try exactGroupRecord(groupID: groupID) != nil
            else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
        } else if try !directoryRecordIsAbsent(recordType: kODRecordTypeGroups) {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        if let expectedGUID, try recordGUID(userRecord) != expectedGUID {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        try userRecord.delete()
    }

    private func deleteExactGroupRecord(groupID: gid_t, expectedGUID: UUID? = nil) throws {
        guard posixUserSnapshot() == nil,
              try directoryRecordIsAbsent(recordType: kODRecordTypeUsers),
              let group = posixGroupSnapshot(),
              group.name == Self.accountName,
              group.groupID == groupID,
              let groupRecord = try exactGroupRecord(groupID: groupID)
        else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        if let expectedGUID, try recordGUID(groupRecord) != expectedGUID {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        try groupRecord.delete()
    }

    private func waitForDeletedRecordAbsence(
        recordType: String,
        posixRecordIsAbsent: () -> Bool
    ) throws {
        try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
            maximumAttempts: BrewMDMServiceRecordDeletionReadback.maximumAttempts,
            pause: BrewMDMServiceRecordDeletionReadback.pause,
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

    private func rollbackHomeDirectory(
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
        try BrewMDMServiceHomeDirectory.rollbackCreation(
            parentDescriptor: parent,
            identity: identity
        )
    }
}
