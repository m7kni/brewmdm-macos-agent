import Testing
@testable import BrewMDMServiceLifecycle

@Suite("BrewMDM service account lifecycle")
struct ServiceAccountLifecycleTests {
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
