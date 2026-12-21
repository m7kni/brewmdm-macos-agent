import Darwin
import Foundation
import OpenDirectory
import Synchronization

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
/// Mutations use OpenDirectory. Post-delete POSIX reads run in a fresh
/// process that can only look up this identity.
package final class DarwinBrewMDMServiceAccountSystem: BrewMDMServiceAccountSystem, @unchecked Sendable {
    fileprivate static let accountName = "brewmdm"
    private static let fullName = "BrewMDM Service"
    private static let shell = "/usr/bin/false"
    private static let hiddenAttribute = "dsAttrTypeNative:IsHidden"
    private static let disabledAuthenticationAuthority = ";DisabledUser;"

    private let node: ODNode
    private let installerExecutable: URL

    package init(installerExecutable: URL) throws {
        self.installerExecutable = installerExecutable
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
        try waitForDeletedRecordAbsence(recordType: kODRecordTypeUsers, isAbsent: { $0.user.value == nil })
        try deleteExactGroupRecord(groupID: groupID, expectedGUID: groupGUID)
        try waitForDeletedRecordAbsence(recordType: kODRecordTypeGroups, isAbsent: { $0.group.value == nil })
    }

    private func recordGUID(_ record: ODRecord) throws -> UUID? {
        let values = try record.values(forAttribute: kODAttributeTypeGUID)
        guard values.count == 1, let value = values.first as? String else { return nil }
        return UUID(uuidString: value)
    }

    package func removeBrewMDMServiceAccountIfExact() throws {
        let readback = removalReadback
        try BrewMDMServiceAccountRemoval.perform(
            inspectState: {
                try readback.state(snapshot: freshPOSIXSnapshot())
            },
            removeHomeDirectory: { userID, groupID in
                try self.removeExactHomeDirectory(userID: userID, groupID: groupID)
            },
            removeUserRecord: { userID, groupID in
                try self.deleteExactUserRecord(userID: userID, groupID: groupID)
            },
            removeGroupRecord: { groupID in
                try self.deleteExactGroupRecord(groupID: groupID)
            },
            readback: readback.afterDeletion { try self.freshPOSIXSnapshot(before: $0) }
        )
    }

    private func freshPOSIXSnapshot(
        before deadline: ContinuousClock.Instant = ContinuousClock.now.advanced(by: .seconds(1))
    ) throws -> BrewMDMServiceAccountPOSIXReadback.Snapshot {
        try BrewMDMServiceAccountPOSIXReadback.read(executable: installerExecutable, before: deadline)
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

    struct POSIXGroupSnapshot: Codable {
        let name: String
        let groupID: gid_t
    }

    struct POSIXUserSnapshot: Codable {
        let name: String
        let userID: uid_t
        let groupID: gid_t
        let homeDirectory: String
        let shell: String
    }

    private func removalState() throws -> BrewMDMServiceAccountRemovalState {
        let group = posixGroupSnapshot()
        let user = posixUserSnapshot()
        return try removalReadback.state(snapshot: .init(user: user, group: group))
    }

    private var removalReadback: RemovalReadback {
        RemovalReadback(
            directoryRecordIsAbsent: { try self.directoryRecordIsAbsent(recordType: $0) },
            groupRecordIsExact: { try self.exactGroupRecord(groupID: $0) != nil },
            userRecordIsExact: { try self.exactUserRecord(userID: $0, groupID: $1) != nil },
            homeDirectoryIsAbsent: { self.homeDirectoryIsAbsent() },
            hasExactHomeDirectory: { self.hasExactHomeDirectory(userID: $0, groupID: $1) }
        )
    }

    struct RemovalReadback {
        let directoryRecordIsAbsent: (String) throws -> Bool
        let groupRecordIsExact: (gid_t) throws -> Bool
        let userRecordIsExact: (uid_t, gid_t) throws -> Bool
        let homeDirectoryIsAbsent: () -> Bool
        let hasExactHomeDirectory: (uid_t, gid_t) -> Bool

        func afterDeletion(
            readPOSIX: @escaping (ContinuousClock.Instant) throws -> BrewMDMServiceAccountPOSIXReadback.Snapshot
        ) -> BrewMDMServiceAccountRemoval.Readback {
            BrewMDMServiceAccountRemoval.Readback(
                inspectAfterUserDeletion: { try state(snapshot: readPOSIX($0)) },
                verifyAbsentBefore: {
                    let snapshot = try readPOSIX($0)
                    // The independent directory and whole-state proofs must
                    // still agree within the same poll.
                    guard snapshot.user.value == nil, snapshot.group.value == nil,
                          try directoryRecordsAreAbsent(),
                          try state(snapshot: readPOSIX($0)) == .absent
                    else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
                }
            )
        }

        private func directoryRecordsAreAbsent() throws -> Bool {
            try directoryRecordIsAbsent(kODRecordTypeUsers) && directoryRecordIsAbsent(kODRecordTypeGroups)
        }

        func state(snapshot: BrewMDMServiceAccountPOSIXReadback.Snapshot) throws -> BrewMDMServiceAccountRemovalState {
            switch (snapshot.group.value, snapshot.user.value) {
            case (nil, nil):
                guard try directoryRecordsAreAbsent(), homeDirectoryIsAbsent() else { return .conflicting }
                return .absent
            case let (.some(group), .some(user)):
                return try DarwinBrewMDMServiceAccountSystem.pairedRemovalState(
                    group: group,
                    user: user,
                    groupRecordIsExact: { try groupRecordIsExact(group.groupID) },
                    userRecordIsExact: { try userRecordIsExact(user.userID, group.groupID) },
                    homeDirectoryIsAbsent: homeDirectoryIsAbsent,
                    hasExactHomeDirectory: { hasExactHomeDirectory(user.userID, group.groupID) }
                )
            case let (.some(group), nil):
                guard try directoryRecordIsAbsent(kODRecordTypeUsers),
                      group.name == DarwinBrewMDMServiceAccountSystem.accountName,
                      try groupRecordIsExact(group.groupID), homeDirectoryIsAbsent()
                else { return .conflicting }
                return .exactGroupOnly(groupID: group.groupID)
            case let (nil, .some(user)):
                guard try directoryRecordIsAbsent(kODRecordTypeGroups),
                      DarwinBrewMDMServiceAccountSystem.posixUserIsExact(user),
                      try userRecordIsExact(user.userID, user.groupID)
                else { return .conflicting }
                let homePresent = !homeDirectoryIsAbsent()
                guard !homePresent || hasExactHomeDirectory(user.userID, user.groupID) else { return .conflicting }
                return .exactUserOnly(userID: user.userID, groupID: user.groupID, homePresent: homePresent)
            }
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
        let snapshot = try freshPOSIXSnapshot()
        guard snapshot.user.value == nil,
              try directoryRecordIsAbsent(recordType: kODRecordTypeUsers),
              let group = snapshot.group.value,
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
        isAbsent: (BrewMDMServiceAccountPOSIXReadback.Snapshot) -> Bool
    ) throws {
        try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
            maximumAttempts: BrewMDMServiceRecordDeletionReadback.maximumAttempts,
            pause: BrewMDMServiceRecordDeletionReadback.pause,
            isAbsentBefore: {
                guard try isAbsent(self.freshPOSIXSnapshot(before: $0)) else { return false }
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

/// A private re-exec of the installer, before any lifecycle composition.
/// The child cannot select another identity, run a lifecycle verb, or mutate.
package enum BrewMDMServiceAccountPOSIXReadback {
    private static let requestKey = "BREWMDM_INTERNAL_SERVICE_ACCOUNT_READBACK"
    private static let maximumReplyBytes = 4_096
    private static let lookupBufferBytes = 32_768
    private static let childLifetimeSeconds = 1
    private static let activeChild = Mutex<Process?>(nil)

    enum Record<Value: Codable>: Codable {
        case absent
        case present(Value)

        var value: Value? {
            if case let .present(value) = self { return value }
            return nil
        }
    }

    struct Snapshot: Codable {
        // Both keys are required. A missing key is not a negative lookup.
        let user: Record<DarwinBrewMDMServiceAccountSystem.POSIXUserSnapshot>
        let group: Record<DarwinBrewMDMServiceAccountSystem.POSIXGroupSnapshot>

        init(
            user: DarwinBrewMDMServiceAccountSystem.POSIXUserSnapshot?,
            group: DarwinBrewMDMServiceAccountSystem.POSIXGroupSnapshot?
        ) {
            self.user = user.map(Record.present) ?? .absent
            self.group = group.map(Record.present) ?? .absent
        }
    }

    package static func runChildIfRequested(arguments: [String]) -> Int32? {
        guard arguments.isEmpty, ProcessInfo.processInfo.environment[requestKey] == "1" else { return nil }
        guard armChildDeadline() else { return EX_SOFTWARE }
        do {
            let snapshot = try Snapshot(user: userSnapshot(), group: groupSnapshot())
            let reply = try JSONEncoder().encode(snapshot)
            // The only writer is this fixed mode. It never fills the pipe and
            // never leaves a descendant holding it open.
            guard reply.count <= maximumReplyBytes else { return EX_SOFTWARE }
            try FileHandle.standardOutput.write(contentsOf: reply)
            return EX_OK
        } catch {
            return EX_SOFTWARE
        }
    }

    private static func armChildDeadline() -> Bool {
        // This runs only in the private child. An ignored disposition or a
        // blocked signal can survive exec, so reset and unblock it first.
        var action = sigaction()
        action.__sigaction_u.__sa_handler = nil // Darwin SIG_DFL
        var unblocked = sigset_t()
        guard sigaction(SIGALRM, &action, nil) == 0,
              sigemptyset(&unblocked) == 0, sigaddset(&unblocked, SIGALRM) == 0,
              pthread_sigmask(SIG_UNBLOCK, &unblocked, nil) == 0
        else { return false }
        // Leave the one-shot timer armed through stdout and exit as well as
        // the lookups. A blocked write must not outlive the child budget.
        var timer = itimerval(it_interval: timeval(), it_value: timeval(tv_sec: childLifetimeSeconds, tv_usec: 0))
        return setitimer(ITIMER_REAL, &timer, nil) == 0
    }

    static func read(executable: URL, before deadline: ContinuousClock.Instant) throws -> Snapshot {
        let stop = min(deadline, ContinuousClock.now.advanced(by: .seconds(childLifetimeSeconds)))
        guard ContinuousClock.now < stop else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        let output = Pipe()
        let child = Process()
        child.executableURL = executable
        child.arguments = []
        child.environment = [requestKey: "1"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        child.terminationHandler = { child in
            releaseChild(child)
            finished.signal()
        }
        // Keep ownership until Foundation observes exit. A poll that times
        // out must not start more children while the existing one is alive.
        let acquired = activeChild.withLock { active in
            guard active == nil else { return false }
            active = child
            return true
        }
        guard acquired else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        do {
            try child.run()
        } catch {
            releaseChild(child)
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        try? output.fileHandleForWriting.close()
        let (seconds, attoseconds) = max(.zero, ContinuousClock.now.duration(to: stop)).components
        let nanoseconds = Int(seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
        guard finished.wait(timeout: .now() + .nanoseconds(nanoseconds)) == .success,
              ContinuousClock.now < stop
        else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        guard child.terminationReason == .exit, child.terminationStatus == EX_OK,
              let reply = try? output.fileHandleForReading.readToEnd()
        else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        return try decode(reply)
    }

    private static func releaseChild(_ child: Process) {
        activeChild.withLock { active in
            if active === child { active = nil }
        }
    }

    static func decode(_ reply: Data) throws -> Snapshot {
        guard reply.count <= maximumReplyBytes,
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: reply)
        else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
        return snapshot
    }

    private static func userSnapshot() throws -> DarwinBrewMDMServiceAccountSystem.POSIXUserSnapshot? {
        var scratch = [CChar](repeating: 0, count: lookupBufferBytes)
        return try scratch.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
            var record = passwd()
            var result: UnsafeMutablePointer<passwd>?
            let status = getpwnam_r(DarwinBrewMDMServiceAccountSystem.accountName, &record, base, buffer.count, &result)
            guard status == 0 else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
            guard result != nil else { return nil }
            guard let nameBytes = record.pw_name, let homeBytes = record.pw_dir, let shellBytes = record.pw_shell,
                  let name = String(validatingCString: nameBytes), let home = String(validatingCString: homeBytes),
                  let shell = String(validatingCString: shellBytes)
            else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
            return .init(name: name, userID: record.pw_uid, groupID: record.pw_gid, homeDirectory: home, shell: shell)
        }
    }

    private static func groupSnapshot() throws -> DarwinBrewMDMServiceAccountSystem.POSIXGroupSnapshot? {
        var scratch = [CChar](repeating: 0, count: lookupBufferBytes)
        return try scratch.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
            var record = group()
            var result: UnsafeMutablePointer<group>?
            let status = getgrnam_r(DarwinBrewMDMServiceAccountSystem.accountName, &record, base, buffer.count, &result)
            guard status == 0 else { throw BrewMDMServiceAccountLifecycleError.readbackFailed }
            guard result != nil else { return nil }
            guard let nameBytes = record.gr_name, let name = String(validatingCString: nameBytes) else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            return .init(name: name, groupID: record.gr_gid)
        }
    }
}
