import Testing
import Darwin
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

        #expect(outcome == .created)
        #expect(system.createCalls == 1)
        #expect(system.inspectCalls == 2)
    }

    @Test("an exact account is left untouched but independently read back")
    func exactAccountIsIdempotent() throws {
        let system = ServiceAccountSystemFixture(states: [.exact, .exact])

        let outcome = try BrewMDMServiceAccountLifecycle(system: system).ensure()

        #expect(outcome == .alreadyPresent)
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

    @Test("a successful create without exact read-back fails")
    func createRequiresExactReadBack() {
        let system = ServiceAccountSystemFixture(states: [.absent, .absent])

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try BrewMDMServiceAccountLifecycle(system: system).ensure()
        }
    }
}

private final class ServiceAccountSystemFixture: BrewMDMServiceAccountSystem, @unchecked Sendable {
    private var states: [BrewMDMServiceAccountState]
    private(set) var createCalls = 0
    private(set) var inspectCalls = 0

    init(states: [BrewMDMServiceAccountState]) {
        self.states = states
    }

    func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState {
        inspectCalls += 1
        guard !states.isEmpty else { throw FixtureError.exhausted }
        return states.removeFirst()
    }

    func createBrewMDMServiceAccount() throws {
        createCalls += 1
    }

    func removeBrewMDMServiceAccountIfExact() throws {}
}

private enum FixtureError: Error {
    case exhausted
}
