import BrewMDMServiceLifecycle
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMHomebrewOwnership

@Suite("Install Homebrew eligibility")
struct InstallHomebrewEligibilityTests {
    @Test("An incomplete Homebrew prefix is refused before account or install state changes", arguments: [false, true])
    func refusesIncompletePrefix(recordedInstall: Bool) {
        let service = LifecycleServiceSystemFixture(initialState: .absent)
        let ownership = LifecycleOwnershipSystemFixture(initiallyMigrated: false, includesBrewExecutable: false)
        let state = LifecycleStateStoreFixture(state: recordedInstall ? .fixture(createdAccount: true) : nil)
        let stages = BrewMDMInstallLifecycleStageRecorder()
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: ownership,
            stateStore: state,
            stageRecorder: stages
        )

        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) {
            try lifecycle.install()
        }
        #expect(service.createCalls == 0)
        #expect(state.writeCalls == 0)
        #expect(ownership.applyCalls == 0)
        #expect(stages.stage == .homebrewOwnershipInspection)
    }
}
