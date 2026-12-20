import Testing
import Darwin
import Foundation
import OpenDirectory
@testable import BrewMDMServiceLifecycle

@Suite("BrewMDM service account lifecycle")
struct ServiceAccountLifecycleTests {
    @Test("group record attributes use OpenDirectory array values")
    func groupRecordAttributesUseArrays() {
        let attributes = BrewMDMServiceDirectoryRecordAttributes.group(groupID: 702)

        #expect(attributes.values.allSatisfy { $0 is [String] })
        #expect((attributes[kODAttributeTypeFullName] as? [String]) == ["BrewMDM Service"])
        #expect((attributes[kODAttributeTypePrimaryGroupID] as? [String]) == ["702"])
    }

    @Test("user record attributes use OpenDirectory array values")
    func userRecordAttributesUseArrays() {
        let attributes = BrewMDMServiceDirectoryRecordAttributes.user(userID: 502, groupID: 702)

        #expect(attributes.values.allSatisfy { $0 is [String] })
        #expect((attributes[kODAttributeTypeFullName] as? [String]) == ["BrewMDM Service"])
        #expect((attributes[kODAttributeTypeNFSHomeDirectory] as? [String]) == ["/var/db/brewmdm"])
        #expect((attributes[kODAttributeTypePrimaryGroupID] as? [String]) == ["702"])
        #expect((attributes[kODAttributeTypeUniqueID] as? [String]) == ["502"])
        #expect((attributes[kODAttributeTypeUserShell] as? [String]) == ["/usr/bin/false"])
        #expect((attributes[kODAttributeTypeAuthenticationAuthority] as? [String]) == [";DisabledUser;"])
    }

    @Test("directory home read-back requires exactly one supported spelling")
    func directoryHomeReadbackRequiresOneSupportedSpelling() {
        let varPath = "/var/db/brewmdm"
        let privatePath = "/private/var/db/brewmdm"
        #expect(BrewMDMServiceAccountHome.matchesDirectoryValues([varPath]))
        #expect(BrewMDMServiceAccountHome.matchesDirectoryValues([privatePath]))

        let refused: [[Any]] = [
            [], [502], [varPath, privatePath], [varPath, varPath],
            ["/tmp/brewmdm"], ["/var/db/./brewmdm"], [privatePath + "/"],
        ]
        for values in refused {
            #expect(!BrewMDMServiceAccountHome.matchesDirectoryValues(values))
        }
    }

    @Test(
        "ensure reuses an exact account with either home spelling from either reader",
        arguments: ["/var/db/brewmdm", "/private/var/db/brewmdm"],
        ["/var/db/brewmdm", "/private/var/db/brewmdm"]
    )
    func ensureReusesAccountWithSupportedHomeReadbacks(posixHome: String, directoryHome: String) throws {
        let system = HomeReadbackAccountSystem(posixHome: posixHome, directoryHome: directoryHome)
        let receipt = try BrewMDMServiceAccountLifecycle(system: system).ensure()
        #expect(receipt == nil)
    }

    @Test("ensure refuses an unsupported home from either reader")
    func ensureRefusesUnsupportedHomeReadback() {
        let supported = "/var/db/brewmdm"
        let unsupported = "/tmp/brewmdm"
        for (posixHome, directoryHome) in [(unsupported, supported), (supported, unsupported)] {
            let system = HomeReadbackAccountSystem(posixHome: posixHome, directoryHome: directoryHome)
            #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
                try BrewMDMServiceAccountLifecycle(system: system).ensure()
            }
        }
    }

    @Test("identifier allocation ignores unsigned views of negative directory sentinels")
    func ignoresNegativeDirectorySentinels() throws {
        let user = geteuid()
        let group = getegid()

        let allocated = try BrewMDMServiceIdentifierAllocator.allocate(
            userIDs: [uid_t.max, uid_t.max - 1, user],
            groupIDs: [gid_t.max, gid_t.max - 1, group]
        )

        #expect(allocated.userID == user + 1)
        #expect(allocated.groupID == group + 1)
    }

    @Test("identifier allocation fails closed when no positive successor exists")
    func rejectsExhaustedPositiveIdentifiers() {
        #expect(throws: BrewMDMServiceAccountLifecycleError.creationFailed) {
            try BrewMDMServiceIdentifierAllocator.allocate(
                userIDs: [uid_t(Int32.max)],
                groupIDs: [gid_t(Int32.max)]
            )
        }
    }

    @Test("an absent account is created and independently read back")
    func createsThenReadsBackExactAccount() throws {
        let system = ServiceAccountSystemFixture(states: [.absent, .exact])

        let outcome = try BrewMDMServiceAccountLifecycle(system: system).ensure()

        #expect(outcome?.ownsWholeAccount == true)
        #expect(system.createCalls == 1)
        #expect(system.inspectCalls == 2)
    }

    @Test("an exact account is left untouched but independently read back")
    func exactAccountIsIdempotent() throws {
        let system = ServiceAccountSystemFixture(states: [.exact, .exact])

        let outcome = try BrewMDMServiceAccountLifecycle(system: system).ensure()

        #expect(outcome == nil)
        #expect(system.createCalls == 0)
        #expect(system.inspectCalls == 2)
    }

    @Test("a conflicting account is never modified")
    func conflictingAccountFailsClosed() {
        let system = ServiceAccountSystemFixture(states: [.conflicting])

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            try BrewMDMServiceAccountLifecycle(system: system).ensure()
        }
        #expect(system.createCalls == 0)
    }

    @Test("a conflict detected while creating remains a conflicting-account failure")
    func createTimeConflictRemainsDistinct() {
        let system = ServiceAccountSystemFixture(
            states: [.absent],
            createError: .conflictingAccount
        )

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            _ = try BrewMDMServiceAccountLifecycle(system: system).ensure()
        }
        #expect(system.createCalls == 1)
    }

    @Test("a successful create without exact read-back fails")
    func createRequiresExactReadBack() {
        let system = ServiceAccountSystemFixture(states: [.absent, .absent])

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try BrewMDMServiceAccountLifecycle(system: system).ensure()
        }
    }

    @Test("a post-mkdir failure removes the new home and rolls back account records")
    func postMkdirFailureRollsBackHomeAndRecords() throws {
        let fixture = try ServiceAccountCreationFixture()

        #expect(throws: ServiceAccountCreationFixtureError.postMkdir) {
            try BrewMDMServiceAccountCreation.perform(
                createRecords: { registerRollback in
                    fixture.createRecords(registerRollback: registerRollback)
                },
                createHomeDirectory: { createdHomeDirectory in
                    try fixture.createHomeThenFail(createdHomeDirectory: &createdHomeDirectory)
                },
                rollbackHomeDirectory: { _ in fixture.removeHomeDirectory() },
                verify: {}
            )
        }

        #expect(fixture.homeDirectoryIsAbsent())
        #expect(!fixture.recordsArePresent)
    }

    @Test("a failed ownership change removes the exact pre-chown home and account records")
    func ownershipFailureRollsBackExactCreatedHomeAndRecords() throws {
        let fixture = try ServiceAccountCreationFixture()

        #expect(throws: BrewMDMServiceAccountLifecycleError.creationFailed) {
            try BrewMDMServiceAccountCreation.perform(
                createRecords: { registerRollback in
                    fixture.createRecords(registerRollback: registerRollback)
                },
                createHomeDirectory: { createdHomeDirectory in
                    try fixture.createHomeWithFailingOwnership(
                        createdHomeDirectory: &createdHomeDirectory
                    )
                },
                rollbackHomeDirectory: { createdHomeDirectory in
                    try fixture.removeCreatedHomeDirectory(createdHomeDirectory)
                },
                verify: {}
            )
        }

        #expect(fixture.homeDirectoryIsAbsent())
        #expect(!fixture.recordsArePresent)
    }

    @Test("a failure before mkdir preserves a pre-existing home")
    func preMkdirFailurePreservesExistingHome() throws {
        let fixture = try ServiceAccountCreationFixture()
        try fixture.createExistingHomeDirectory()
        var removeHomeDirectoryCalled = false

        #expect(throws: ServiceAccountCreationFixtureError.preMkdir) {
            try BrewMDMServiceAccountCreation.perform(
                createRecords: { registerRollback in
                    fixture.createRecords(registerRollback: registerRollback)
                },
                createHomeDirectory: { (_: inout ServiceAccountCreationFixture.CreatedHome?) in
                    throw ServiceAccountCreationFixtureError.preMkdir
                },
                rollbackHomeDirectory: { _ in
                    removeHomeDirectoryCalled = true
                    fixture.removeHomeDirectory()
                },
                verify: {}
            )
        }

        #expect(!removeHomeDirectoryCalled)
        #expect(fixture.homeDirectoryExists())
        #expect(!fixture.recordsArePresent)
    }

    @Test("account removal resumes after the home was removed but user deletion failed")
    func removalResumesAfterHomeRemoval() throws {
        let fixture = ServiceAccountRemovalFixture(
            state: .exact(userID: 502, groupID: 702, homePresent: true),
            failure: .user
        )

        #expect(throws: ServiceAccountRemovalFixtureError.injected) {
            try fixture.remove()
        }
        #expect(fixture.state == .exact(userID: 502, groupID: 702, homePresent: false))

        fixture.failure = nil
        try fixture.remove()

        #expect(fixture.state == .absent)
        #expect(fixture.removeHomeCalls == 1)
        #expect(fixture.removeUserCalls == 2)
        #expect(fixture.removeGroupCalls == 1)
        #expect(fixture.verifyCalls == 1)
    }

    @Test("account removal resumes after the user was removed but group deletion failed")
    func removalResumesAfterUserRemoval() throws {
        let fixture = ServiceAccountRemovalFixture(
            state: .exact(userID: 502, groupID: 702, homePresent: false),
            failure: .group
        )

        #expect(throws: ServiceAccountRemovalFixtureError.injected) {
            try fixture.remove()
        }
        #expect(fixture.state == .exactGroupOnly(groupID: 702))

        fixture.failure = nil
        try fixture.remove()

        #expect(fixture.state == .absent)
        #expect(fixture.removeHomeCalls == 0)
        #expect(fixture.removeUserCalls == 1)
        #expect(fixture.removeGroupCalls == 2)
        #expect(fixture.verifyCalls == 1)
    }

    @Test("account removal converges when the group is already absent")
    func removalConvergesFromUserOnlyState() throws {
        let fixture = ServiceAccountRemovalFixture(
            state: .exactUserOnly(userID: 502, groupID: 702, homePresent: true)
        )

        try fixture.remove()

        #expect(fixture.state == .absent)
        #expect(fixture.removeHomeCalls == 1)
        #expect(fixture.removeUserCalls == 1)
        #expect(fixture.removeGroupCalls == 0)
        #expect(fixture.verifyCalls == 1)
    }

    @Test("account removal refuses an unclassified partial record state")
    func removalRejectsConflictingPartialState() {
        let fixture = ServiceAccountRemovalFixture(state: .conflicting)

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try fixture.remove()
        }
        #expect(fixture.removeHomeCalls == 0)
        #expect(fixture.removeUserCalls == 0)
        #expect(fixture.removeGroupCalls == 0)
        #expect(fixture.verifyCalls == 0)
    }

    @Test("one removal retries stale read-back after both record deletions")
    func oneRemovalRetriesBothRecordDeletionReadbacks() throws {
        var state = BrewMDMServiceAccountRemovalState.exact(
            userID: 502,
            groupID: 702,
            homePresent: true
        )
        var userObservations = [false, true]
        var groupObservations = [false, true]
        var removalOrder: [String] = []
        var pauses = 0

        try BrewMDMServiceAccountRemoval.perform(
            inspectState: { state },
            removeHomeDirectory: { _, _ in
                removalOrder.append("home")
                state = .exact(userID: 502, groupID: 702, homePresent: false)
            },
            removeUserRecord: { _, _ in
                removalOrder.append("user")
                state = .exactGroupOnly(groupID: 702)
                try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
                    maximumAttempts: 3,
                    pause: { pauses += 1 },
                    isAbsent: { userObservations.removeFirst() }
                )
            },
            removeGroupRecord: { _ in
                removalOrder.append("group")
                state = .absent
                try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
                    maximumAttempts: 3,
                    pause: { pauses += 1 },
                    isAbsent: { groupObservations.removeFirst() }
                )
            },
            verifyAbsent: {
                guard state == .absent else {
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                }
            }
        )

        #expect(state == .absent)
        #expect(removalOrder == ["home", "user", "group"])
        #expect(userObservations.isEmpty)
        #expect(groupObservations.isEmpty)
        #expect(pauses == 2)
    }

    @Test("persistent disagreement never authorises the next deletion or reports success", arguments: [true, false])
    func unboundRemovalRejectsPersistentConflict(afterUser: Bool) {
        var mutations: [String] = []
        var pauses = 0
        var verifications = 0
        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try BrewMDMServiceAccountRemoval.perform(
                inspectState: {
                    guard mutations.isEmpty else { return .conflicting }
                    return afterUser ? .exact(userID: 502, groupID: 702, homePresent: false)
                        : .exactGroupOnly(groupID: 702)
                },
                removeHomeDirectory: { _, _ in mutations.append("home") },
                removeUserRecord: { _, _ in mutations.append("user") },
                removeGroupRecord: { _ in mutations.append("group") },
                verifyAbsent: {
                    verifications += 1
                    throw BrewMDMServiceAccountLifecycleError.readbackFailed
                },
                maximumAttempts: 3,
                pause: { pauses += 1 }
            )
        }
        #expect(mutations == (afterUser ? ["user"] : ["group"]))
        #expect(pauses == 2)
        #expect(verifications == (afterUser ? 0 : 3))
    }

    @Test("record deletion read-back fails closed after its bounded attempts")
    func recordDeletionReadbackRejectsPersistentPresence() {
        var observations = 0
        var pauses = 0

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
                maximumAttempts: 3,
                pause: { pauses += 1 },
                isAbsent: {
                    observations += 1
                    return false
                }
            )
        }

        #expect(observations == 3)
        #expect(pauses == 2)
    }

    @Test("record deletion read-back retries a temporarily unavailable lookup")
    func recordDeletionReadbackRetriesUnavailableLookup() throws {
        var observations = 0
        var pauses = 0

        try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
            maximumAttempts: 3,
            pause: { pauses += 1 },
            isAbsent: {
                observations += 1
                if observations == 1 {
                    throw FixtureError.lookupUnavailable
                }
                return observations == 3
            }
        )

        #expect(observations == 3)
        #expect(pauses == 2)
    }

    @Test("record deletion read-back never treats an unavailable lookup as absence")
    func recordDeletionReadbackFailsClosedWhenLookupStaysUnavailable() {
        var observations = 0

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
                maximumAttempts: 3,
                pause: {},
                isAbsent: {
                    observations += 1
                    throw FixtureError.lookupUnavailable
                }
            )
        }

        #expect(observations == 3)
    }

    @Test("ensure recovers an interrupted creation's empty root-style home")
    func ensureRecoversInterruptedCreation() throws {
        let system = try InterruptedHomeAccountSystem()
        try system.createHome()

        let outcome = try BrewMDMServiceAccountLifecycle(system: system).ensure()

        #expect(outcome?.ownsWholeAccount == false)
        #expect(system.adoptions == 1)
    }

    @Test("ensure refuses a non-empty existing home and leaves it alone")
    func ensureRefusesNonEmptyHome() throws {
        let system = try InterruptedHomeAccountSystem()
        try system.createHome()
        let kept = system.homeURL.appending(path: "kept", directoryHint: .notDirectory)
        try Data("kept".utf8).write(to: kept)

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            _ = try BrewMDMServiceAccountLifecycle(system: system).ensure()
        }

        #expect(system.adoptions == 0)
        #expect(FileManager.default.fileExists(atPath: kept.path))
    }

    @Test("ensure refuses an existing home with the wrong owner")
    func ensureRefusesWronglyOwnedHome() throws {
        let otherCreator = geteuid() == uid_t.max ? 0 : geteuid() + 1
        let system = try InterruptedHomeAccountSystem(creatorUserID: otherCreator)
        try system.createHome()

        #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
            _ = try BrewMDMServiceAccountLifecycle(system: system).ensure()
        }

        #expect(system.adoptions == 0)
    }

    @Test("ensure refuses a symlink or a non-private home at the fixed name")
    func ensureRefusesSymlinkAndNonPrivateHome() throws {
        let linked = try InterruptedHomeAccountSystem()
        let target = linked.parentURL.appending(path: "target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: linked.homeURL, withDestinationURL: target)
        let shared = try InterruptedHomeAccountSystem()
        try shared.createHome(mode: S_IRWXU | S_IRGRP | S_IXGRP)

        for system in [linked, shared] {
            #expect(throws: BrewMDMServiceAccountLifecycleError.conflictingAccount) {
                _ = try BrewMDMServiceAccountLifecycle(system: system).ensure()
            }
            #expect(system.adoptions == 0)
        }
    }

    @Test("only a conflicting removal state is offered to the interrupted-creation check")
    func inspectionOffersOnlyConflictingState() throws {
        let others: [(BrewMDMServiceAccountRemovalState, BrewMDMServiceAccountState)] = [
            (.absent, .absent),
            (.exact(userID: 502, groupID: 702, homePresent: true), .exact),
            (.exact(userID: 502, groupID: 702, homePresent: false), .teardownInProgress),
            (.exactGroupOnly(groupID: 702), .teardownInProgress),
            (.exactUserOnly(userID: 502, groupID: 702, homePresent: true), .teardownInProgress),
        ]
        for (removal, expected) in others {
            let state = BrewMDMServiceAccountInspection.state(
                removalState: removal,
                isInterruptedCreation: {
                    Issue.record("a non-conflicting state must not be reclassified")
                    return true
                }
            )
            #expect(state == expected)
        }
        #expect(BrewMDMServiceAccountInspection.state(
            removalState: .conflicting,
            isInterruptedCreation: { true }
        ) == .interruptedCreation)
        #expect(BrewMDMServiceAccountInspection.state(
            removalState: .conflicting,
            isInterruptedCreation: { false }
        ) == .conflicting)
    }
}

/// Replaces the system reads, not the classification of the paired account.
private struct HomeReadbackAccountSystem: BrewMDMServiceAccountSystem {
    let posixHome: String
    let directoryHome: String

    func inspectBrewMDMServiceAccount() -> BrewMDMServiceAccountState {
        let removalState = DarwinBrewMDMServiceAccountSystem.pairedRemovalState(
            group: .init(name: "brewmdm", groupID: 702),
            user: .init(
                name: "brewmdm", userID: 502, groupID: 702,
                homeDirectory: posixHome, shell: "/usr/bin/false"
            ),
            groupRecordIsExact: { true },
            userRecordIsExact: { BrewMDMServiceAccountHome.matchesDirectoryValues([directoryHome]) },
            homeDirectoryIsAbsent: { false },
            hasExactHomeDirectory: { true }
        )
        return BrewMDMServiceAccountInspection.state(removalState: removalState, isInterruptedCreation: { false })
    }

    func createBrewMDMServiceAccount() throws -> BrewMDMServiceAccountCreationReceipt {
        Issue.record("an existing account must not be changed")
        throw BrewMDMServiceAccountLifecycleError.creationFailed
    }

    func removeBrewMDMServiceAccountIfExact() throws {
        Issue.record("ensure must not remove an existing account")
        throw BrewMDMServiceAccountLifecycleError.readbackFailed
    }
}

/// Drives the lifecycle over a real directory: until the home is adopted the
/// account reads as production's conflicting removal state, so only the real
/// interrupted-creation check can open the recovery path.
private final class InterruptedHomeAccountSystem: BrewMDMServiceAccountSystem, @unchecked Sendable {
    let parentURL: URL
    let homeURL: URL
    private let creatorUserID: uid_t
    private(set) var adoptions = 0

    init(creatorUserID: uid_t = geteuid()) throws {
        self.creatorUserID = creatorUserID
        parentURL = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-interrupted-\(UUID().uuidString)", directoryHint: .isDirectory)
        homeURL = parentURL.appending(path: "brewmdm", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: parentURL) }

    func createHome(mode: mode_t = S_IRWXU) throws {
        guard mkdir(homeURL.path, mode) == 0,
              chmod(homeURL.path, mode) == 0,
              lchown(homeURL.path, geteuid(), getegid()) == 0
        else { throw POSIXError(.EIO) }
    }

    private func withParent<Value>(_ body: (Int32) throws -> Value) throws -> Value {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(parent) }
        return try body(parent)
    }

    func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState {
        try BrewMDMServiceAccountInspection.state(
            removalState: adoptions > 0
                ? .exact(userID: geteuid(), groupID: getegid(), homePresent: true)
                : .conflicting,
            isInterruptedCreation: {
                try self.withParent {
                    BrewMDMServiceHomeDirectory.isInterruptedCreation(
                        parentDescriptor: $0,
                        creatorUserID: self.creatorUserID,
                        creatorGroupID: getegid()
                    )
                }
            }
        )
    }

    func createBrewMDMServiceAccount() throws -> BrewMDMServiceAccountCreationReceipt {
        let identity = try withParent { parent in
            var identity: BrewMDMServiceHomeDirectoryCreationIdentity?
            try BrewMDMServiceHomeDirectory.create(
                parentDescriptor: parent,
                intendedUserID: geteuid(),
                intendedGroupID: getegid(),
                createdIdentity: &identity,
                callerUserID: creatorUserID,
                callerGroupID: getegid()
            )
            return try #require(identity)
        }
        adoptions += 1
        return .recovered {
            try self.withParent { try BrewMDMServiceHomeDirectory.rollbackCreation(parentDescriptor: $0, identity: identity) }
        }
    }

    func removeBrewMDMServiceAccountIfExact() throws {}
}

private final class ServiceAccountSystemFixture: BrewMDMServiceAccountSystem, @unchecked Sendable {
    private var states: [BrewMDMServiceAccountState]
    private let createError: BrewMDMServiceAccountLifecycleError?
    private(set) var createCalls = 0
    private(set) var inspectCalls = 0

    init(
        states: [BrewMDMServiceAccountState],
        createError: BrewMDMServiceAccountLifecycleError? = nil
    ) {
        self.states = states
        self.createError = createError
    }

    func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState {
        inspectCalls += 1
        guard !states.isEmpty else { throw FixtureError.exhausted }
        return states.removeFirst()
    }

    func createBrewMDMServiceAccount() throws -> BrewMDMServiceAccountCreationReceipt {
        createCalls += 1
        if let createError { throw createError }
        return .fresh {}
    }

    func removeBrewMDMServiceAccountIfExact() throws {}
}

private enum FixtureError: Error {
    case exhausted
    case lookupUnavailable
}

private final class ServiceAccountCreationFixture {
    enum CreatedHome {
        case created
    }

    private let parentURL: URL
    private let homeURL: URL
    private var groupRecordPresent = false
    private var userRecordPresent = false

    var recordsArePresent: Bool { groupRecordPresent || userRecordPresent }

    init() throws {
        parentURL = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-service-account-\(UUID().uuidString)", directoryHint: .isDirectory)
        homeURL = parentURL.appending(path: "brewmdm", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: parentURL) }

    func createRecords(registerRollback: (@escaping () -> Void) -> Void) {
        groupRecordPresent = true
        registerRollback { self.groupRecordPresent = false }
        userRecordPresent = true
        registerRollback { self.userRecordPresent = false }
    }

    func createHomeThenFail(createdHomeDirectory: inout CreatedHome?) throws {
        guard mkdir(homeURL.path, S_IRWXU) == 0 else {
            throw ServiceAccountCreationFixtureError.mkdir
        }
        createdHomeDirectory = .created
        throw ServiceAccountCreationFixtureError.postMkdir
    }

    func createHomeWithFailingOwnership(
        createdHomeDirectory: inout BrewMDMServiceHomeDirectoryCreationIdentity?
    ) throws {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(parent) }
        try BrewMDMServiceHomeDirectory.create(
            parentDescriptor: parent,
            intendedUserID: geteuid() + 1,
            intendedGroupID: getegid() + 1,
            createdIdentity: &createdHomeDirectory,
            changeOwner: { _, _, _ in -1 }
        )
    }

    func removeCreatedHomeDirectory(
        _ createdHomeDirectory: BrewMDMServiceHomeDirectoryCreationIdentity
    ) throws {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(parent) }
        try BrewMDMServiceHomeDirectory.rollbackCreation(
            parentDescriptor: parent,
            identity: createdHomeDirectory
        )
    }

    func createExistingHomeDirectory() throws {
        guard mkdir(homeURL.path, S_IRWXU) == 0 else {
            throw ServiceAccountCreationFixtureError.mkdir
        }
    }

    func removeHomeDirectory() {
        _ = rmdir(homeURL.path)
    }

    func homeDirectoryIsAbsent() -> Bool {
        var status = stat()
        if lstat(homeURL.path, &status) == 0 { return false }
        return errno == ENOENT
    }

    func homeDirectoryExists() -> Bool {
        var status = stat()
        return lstat(homeURL.path, &status) == 0
    }
}

private enum ServiceAccountCreationFixtureError: Error {
    case mkdir
    case preMkdir
    case postMkdir
}

private final class ServiceAccountRemovalFixture {
    enum Failure {
        case user
        case group
    }

    var state: BrewMDMServiceAccountRemovalState
    var failure: Failure?
    private(set) var removeHomeCalls = 0
    private(set) var removeUserCalls = 0
    private(set) var removeGroupCalls = 0
    private(set) var verifyCalls = 0

    init(state: BrewMDMServiceAccountRemovalState, failure: Failure? = nil) {
        self.state = state
        self.failure = failure
    }

    func remove() throws {
        try BrewMDMServiceAccountRemoval.perform(
            inspectState: { self.state },
            removeHomeDirectory: { userID, groupID in
                self.removeHomeCalls += 1
                guard self.state == .exact(
                    userID: userID,
                    groupID: groupID,
                    homePresent: true
                ) || self.state == .exactUserOnly(
                    userID: userID,
                    groupID: groupID,
                    homePresent: true
                ) else {
                    throw ServiceAccountRemovalFixtureError.invalidTransition
                }
                if case .exactUserOnly = self.state {
                    self.state = .exactUserOnly(
                        userID: userID,
                        groupID: groupID,
                        homePresent: false
                    )
                } else {
                    self.state = .exact(
                        userID: userID,
                        groupID: groupID,
                        homePresent: false
                    )
                }
            },
            removeUserRecord: { userID, groupID in
                self.removeUserCalls += 1
                guard self.state == .exact(
                    userID: userID,
                    groupID: groupID,
                    homePresent: false
                ) || self.state == .exactUserOnly(
                    userID: userID,
                    groupID: groupID,
                    homePresent: false
                ) else {
                    throw ServiceAccountRemovalFixtureError.invalidTransition
                }
                if self.failure == .user {
                    throw ServiceAccountRemovalFixtureError.injected
                }
                if case .exactUserOnly = self.state {
                    self.state = .absent
                } else {
                    self.state = .exactGroupOnly(groupID: groupID)
                }
            },
            removeGroupRecord: { groupID in
                self.removeGroupCalls += 1
                guard self.state == .exactGroupOnly(groupID: groupID) else {
                    throw ServiceAccountRemovalFixtureError.invalidTransition
                }
                if self.failure == .group {
                    throw ServiceAccountRemovalFixtureError.injected
                }
                self.state = .absent
            },
            verifyAbsent: {
                self.verifyCalls += 1
                guard self.state == .absent else {
                    throw ServiceAccountRemovalFixtureError.invalidTransition
                }
            }
        )
    }
}

private enum ServiceAccountRemovalFixtureError: Error {
    case injected
    case invalidTransition
}
