import Testing

@testable import BrewMDMMacOSProcess

@Suite("managed script schedule and description")
struct ManagedScriptScheduleTests {
    @Test("a script that never started is due")
    func firstRunIsDue() {
        #expect(ManagedScriptSchedule.once.isDue(revision: 1, lastStart: nil, now: 0))
        #expect(ManagedScriptSchedule.every(seconds: 60).isDue(revision: 1, lastStart: nil, now: 0))
    }

    @Test("a run-once script runs again only for a later revision")
    func onceIsPerRevision() {
        let last = ManagedScriptRunRecord(revision: 3, startedAt: 100)
        #expect(!ManagedScriptSchedule.once.isDue(revision: 3, lastStart: last, now: 1_000_000))
        #expect(!ManagedScriptSchedule.once.isDue(revision: 2, lastStart: last, now: 1_000_000))
        #expect(ManagedScriptSchedule.once.isDue(revision: 4, lastStart: last, now: 100))
    }

    @Test("a recurring script is due at its interval or a later revision, not on clock rollback")
    func everyFollowsInterval() {
        let last = ManagedScriptRunRecord(revision: 3, startedAt: 100)
        let schedule = ManagedScriptSchedule.every(seconds: 60)
        #expect(!schedule.isDue(revision: 3, lastStart: last, now: 159))
        #expect(schedule.isDue(revision: 3, lastStart: last, now: 160))
        #expect(schedule.isDue(revision: 4, lastStart: last, now: 101))
        #expect(!schedule.isDue(revision: 2, lastStart: last, now: 160))
        #expect(!schedule.isDue(revision: 3, lastStart: last, now: 99))
        #expect(!schedule.isDue(revision: 4, lastStart: last, now: 99))
    }

    @Test("a script's description does not carry its body")
    func descriptionHidesBody() {
        let value = ManagedScript(
            identity: "a", revision: 1, purpose: .admin, interpreter: .zsh, executionContext: .coordinatorRoot,
            schedule: .once, runLimits: ManagedScriptRunLimits(timeoutMilliseconds: 1000, outputBytesPerStream: 128),
            body: "body-marker"
        )
        #expect(!String(describing: value).contains("body-marker"))
        #expect(!String(reflecting: value).contains("body-marker"))
        var dumped = ""
        dump(value, to: &dumped)
        #expect(!dumped.contains("body-marker"))
    }
}
