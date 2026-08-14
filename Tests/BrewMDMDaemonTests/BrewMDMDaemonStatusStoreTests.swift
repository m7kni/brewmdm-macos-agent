import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon companion status projection")
struct BrewMDMDaemonStatusStoreTests {
    @Test("merges read-only companion details without weakening enrollment state")
    func recordsDetails() throws {
        let store = BrewMDMDaemonStatusStore()
        let active = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(),
            operation: .install,
            targetKind: .formula,
            targetIdentity: "example/tools/utility",
            state: .running,
            finishedAt: nil
        )

        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        try store.recordCheckIn(at: 1_785_751_800)
        try store.recordCompliance(.nonCompliant)
        try store.recordOperations(active: active, recent: nil)
        store.update(BrewMDMDaemonStatusSnapshot(state: .failedClosed))

        let snapshot = store.daemonStatus()
        #expect(snapshot.state == .failedClosed)
        #expect(snapshot.lastCheckInAt == 1_785_751_800)
        #expect(snapshot.compliance == .nonCompliant)
        #expect(snapshot.activeOperation == active)
    }

    @Test("an awaiting-approval presentation carries no prior enrolled details")
    func pendingEnrollmentClearsDetails() throws {
        let store = BrewMDMDaemonStatusStore()
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        try store.recordCheckIn(at: 1_785_751_800)

        store.update(try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_900,
            locatorRotated: false
        ))

        let snapshot = store.daemonStatus()
        #expect(snapshot.state == .awaitingApproval)
        #expect(snapshot.lastCheckInAt == nil)
        #expect(snapshot.compliance == .notEvaluated)
        #expect(throws: BrewMDMDaemonStatusError.invalidSnapshot) {
            try store.recordCompliance(.compliant)
        }
    }

    @Test("projects the retained daemon operation through the existing status provider")
    func projectsJournalOperation() throws {
        let active = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(),
            operation: .upgrade,
            targetKind: .formula,
            targetIdentity: "example/tools/utility",
            state: .running,
            finishedAt: nil
        )
        let store = BrewMDMDaemonStatusStore(operationProjection: {
            BrewMDMDaemonOperationProjection(
                active: active,
                recent: nil,
                lastCheckInAt: 1_785_751_800
            )
        })
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))

        #expect(store.daemonStatus().activeOperation == active)
        #expect(store.daemonStatus().recentOperation == nil)
        #expect(store.daemonStatus().lastCheckInAt == 1_785_751_800)
    }

    @Test("keeps the active operation out of completed history")
    func excludesActiveOperationFromHistory() throws {
        let active = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(),
            operation: .upgrade,
            targetKind: .formula,
            targetIdentity: "example/tools/utility",
            state: .running,
            finishedAt: nil
        )
        let store = BrewMDMDaemonStatusStore(operationProjection: {
            BrewMDMDaemonOperationProjection(
                active: active,
                recent: nil,
                history: [active],
                lastCheckInAt: 1_785_751_800
            )
        })
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))

        let snapshot = store.daemonStatus()
        #expect(snapshot.activeOperation == active)
        #expect(snapshot.operationHistory.isEmpty)
    }
}
