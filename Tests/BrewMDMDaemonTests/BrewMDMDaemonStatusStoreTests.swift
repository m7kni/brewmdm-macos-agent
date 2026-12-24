import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon companion status projection")
struct BrewMDMDaemonStatusStoreTests {
    @Test("Script activity ends only after the last runner finishes")
    func scriptActivity() {
        let store = BrewMDMDaemonStatusStore(
            operationProjection: { nil }, upgradeDeferralProjection: { [] }, runnerActive: { false }
        )
        #expect(!store.daemonStatus().scriptRunning)
        store.policyScriptActivityChanged(true)
        store.policyScriptActivityChanged(true)
        store.policyScriptActivityChanged(false)
        #expect(store.daemonStatus().scriptRunning)
        store.policyScriptActivityChanged(false)
        #expect(!store.daemonStatus().scriptRunning)
        let separate = BrewMDMDaemonStatusStore(
            operationProjection: { nil }, upgradeDeferralProjection: { [] }, runnerActive: { true }
        )
        #expect(separate.daemonStatus().scriptRunning)
    }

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
        #expect(snapshot.complianceOutcome == nil)
    }

    @Test("preserves supplied compliance outcomes across rebuilds and clears an absent outcome")
    func preservesAndClearsComplianceOutcome() throws {
        let store = BrewMDMDaemonStatusStore()
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        try store.recordCompliance(.nonCompliant, outcome: .containmentBreach)
        try store.recordCheckIn(at: 1_785_751_800)
        try store.recordOperations(active: nil, recent: nil)
        #expect(store.daemonStatus().complianceOutcome == .containmentBreach)

        try store.recordCompliance(.nonCompliant, outcome: nil)
        #expect(store.daemonStatus().complianceOutcome == nil)
    }

    @Test("preserves a supplied outcome when the receipt is compliant")
    func preservesCompliantReceiptOutcome() throws {
        let store = BrewMDMDaemonStatusStore()
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))

        try store.recordCompliance(.compliant, outcome: .executedContained)

        #expect(store.daemonStatus().compliance == .compliant)
        #expect(store.daemonStatus().complianceOutcome == .executedContained)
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

    @Test("an awaiting-approval presentation preserves durable endpoint-log truth")
    func pendingEnrollmentPreservesEndpointLogStatus() throws {
        let store = BrewMDMDaemonStatusStore(operationProjection: { nil })
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        let enabled = try BrewMDMDaemonEndpointLogStreamStatus(
            state: .enabled,
            expiresAt: 1_785_751_900
        )
        try store.recordEndpointLogStream(enabled)

        store.update(try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: false
        ))

        #expect(store.daemonStatus().endpointLogStream == enabled)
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

    @Test("a live check-in after a clock correction supersedes the retained operation")
    func liveCheckInAfterClockCorrection() throws {
        let store = BrewMDMDaemonStatusStore(operationProjection: {
            BrewMDMDaemonOperationProjection(active: nil, recent: nil, lastCheckInAt: 1_785_838_200)
        }, upgradeDeferralProjection: { [] })
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        #expect(store.daemonStatus().lastCheckInAt == 1_785_838_200)
        try store.recordCheckIn(at: 1_785_751_800)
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

    @Test("projects active upgrade deferrals even when no active operation is in the journal")
    func projectsUpgradeDeferralsFromProjection() throws {
        let deferral = try BrewMDMDaemonUpgradeDeferralSummary(
            presentationID: UUID(),
            targetKind: .cask,
            targetIdentity: "homebrew/cask/fixture-editor",
            targetVersion: "2.1.0",
            state: .deferredBlockingProcess,
            deadlineDisposition: .notReached,
            deadlineAt: 1_800_086_400,
            deferralCount: 2,
            observedBlockingProcessCount: 1,
            observedAt: 1_800_000_000
        )
        let store = BrewMDMDaemonStatusStore(
            operationProjection: { nil },
            upgradeDeferralProjection: { [deferral] }
        )
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))

        let snapshot = store.daemonStatus()
        #expect(snapshot.upgradeDeferrals == [deferral])
        #expect(snapshot.activeOperation == nil)
    }
}
