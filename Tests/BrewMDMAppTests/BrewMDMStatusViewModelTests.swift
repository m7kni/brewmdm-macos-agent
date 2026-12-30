import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMApp

@Suite("BrewMDM native status companion")
struct BrewMDMStatusViewModelTests {
    @Test("administrator contact action appears only when daemon status carries the verified projection")
    @MainActor
    func presentsAdministratorContactAction() async throws {
        let contact = BrewMDMDaemonAdministratorContact(email: "it-support@example.com")
        let snapshot = try BrewMDMDaemonStatusSnapshot.status(
            state: .enrolled,
            lastCheckInAt: nil,
            compliance: .notEvaluated,
            activeOperation: nil,
            recentOperation: nil,
            administratorContact: contact
        )
        let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))

        await model.refresh()

        #expect(model.administratorContact == contact)
        #expect(model.administratorContactActionURL == URL(string: "mailto:it-support@example.com"))

        let absent = BrewMDMStatusViewModel(
            client: StatusClientFixture(snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled))
        )
        await absent.refresh()
        #expect(absent.administratorContact == nil)
        #expect(absent.administratorContactActionURL == nil)
    }

    @Test("a waiting report is named for what it waits for wherever status is written")
    @MainActor
    func waitingReportIsNamed() async throws {
        let waiting = try BrewMDMDaemonStatusSnapshot.notConverging(reason: .reportDeliveryWaiting)
        let model = BrewMDMStatusViewModel(client: SequencedStatusClient(responses: [
            .snapshot(BrewMDMDaemonStatusSnapshot(state: .enrolled)), .snapshot(waiting),
        ]))

        await model.refresh()
        await model.refresh()

        // The menu bar accessibility label and the diagnostics row read this.
        #expect(model.statusLabel == "Enrolled · changes waiting")
        #expect(model.statusTransitions.map(\.text).contains("Status: Enrolled · changes waiting"))
        #expect(BrewMDMNativePresentation.lastKnownState(waiting) == "Enrolled · changes waiting")
    }

    @Test("a waiting report leaves every enrolled surface available")
    @MainActor
    func waitingReportStaysEnrolled() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.notConverging(reason: .reportDeliveryWaiting)
        let model = BrewMDMStatusViewModel(client: NativeUpdatesStatusClient(snapshot: snapshot))

        await model.refresh()

        #expect(model.status == .notConverging(.reportDeliveryWaiting))
        #expect(model.pendingNativeUpdatesClient != nil)
        for destination in BrewMDMMainDestination.allCases {
            #expect(destination.isEnabled(status: model.status, connection: .connected))
        }
        #expect(
            BrewMDMNativePresentation.menuBar(
                status: model.status, snapshot: snapshot, connection: .connected)
                == BrewMDMNativePresentation.menuBar(
                    status: .enrolled, snapshot: snapshot, connection: .connected))
        let flow = BrewMDMFirstRunFlow(step: .live)
        flow.observe(status: model.status)
        #expect(flow.step == .enrolled(newlyApproved: false))
    }

    @Test("renders every closed daemon status from a status fixture")
    @MainActor
    func rendersClosedStatuses() async {
        for (snapshot, expected) in [
            (BrewMDMDaemonStatusSnapshot(state: .starting), BrewMDMAppStatus.starting),
            (BrewMDMDaemonStatusSnapshot(state: .notConfigured), .notConfigured),
            (BrewMDMDaemonStatusSnapshot(state: .enrolled), .enrolled),
            (BrewMDMDaemonStatusSnapshot(state: .failedClosed), .failedClosed),
        ] {
            let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))
            await model.refresh()
            #expect(model.status == expected)
        }
    }

    @Test("run refreshes and sleeps without preparing notification authorization")
    @MainActor
    func runsWithoutPreparingNotifications() async {
        let notifications = NotificationRecorder()
        let sleeper = SleepRecorder()
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            notifications: notifications,
            sleep: { try await sleeper.sleep(seconds: $0) }
        )

        await model.run()

        #expect(await notifications.prepareCount == 0)
        #expect(await sleeper.values == [
            BrewMDMStatusViewModel.statusRefreshIntervalSeconds,
        ])
    }

    @Test("prepares notification authorization only when explicitly requested")
    @MainActor
    func explicitlyPreparesNotifications() async {
        let notifications = NotificationRecorder()
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)),
            notifications: notifications
        )

        await model.prepareNotifications()

        #expect(await notifications.prepareCount == 1)
    }

    @Test("presents enrolled non-convergence with its closed blocking reason")
    @MainActor
    func rendersNonConvergence() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.notConverging(
            reason: .inventoryPublicationUnavailable
        )
        let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))

        await model.refresh()

        #expect(model.status == .notConverging(.inventoryPublicationUnavailable))
        #expect(model.statusLabel == "Needs attention")
    }

    @Test("uses the approved labels for approval and unavailable states")
    @MainActor
    func usesApprovedStatusLabels() async throws {
        let awaiting = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=K7Q4M2XZ",
            locatorCode: "K7Q4M2XZ",
            expiresAt: 1_000,
            locatorRotated: false
        )
        let awaitingModel = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: awaiting))
        let unavailableModel = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: nil))

        await awaitingModel.refresh()
        await unavailableModel.refresh()

        #expect(awaitingModel.statusLabel == "Waiting for approval")
        #expect(unavailableModel.statusLabel == "Status is unavailable")
    }

    @Test("shares one enrollment-expiry announcement sequence across surfaces")
    @MainActor
    func announcesEnrollmentExpiryThresholdsOnce() {
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(snapshot: BrewMDMDaemonStatusSnapshot(state: .starting))
        )
        let expiry: UInt64 = 1_000

        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: expiry,
            now: Date(timeIntervalSince1970: 699)
        ) == nil)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: expiry,
            now: Date(timeIntervalSince1970: 700)
        ) == BrewMDMEnrollmentAccessibility.fiveMinutesAnnouncement)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: expiry,
            now: Date(timeIntervalSince1970: 699)
        ) == nil)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: expiry,
            now: Date(timeIntervalSince1970: 700)
        ) == nil)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: expiry,
            now: Date(timeIntervalSince1970: 899)
        ) == nil)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: expiry,
            now: Date(timeIntervalSince1970: 941)
        ) == BrewMDMEnrollmentAccessibility.oneMinuteAnnouncement)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: expiry,
            now: Date(timeIntervalSince1970: 1_000)
        ) == BrewMDMEnrollmentAccessibility.expiredAnnouncement)
    }

    @Test("uses the most urgent crossed enrollment threshold and resets for a new expiry")
    @MainActor
    func handlesSkippedAndReissuedEnrollmentExpiry() {
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(snapshot: BrewMDMDaemonStatusSnapshot(state: .starting))
        )

        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: 1_000,
            now: Date(timeIntervalSince1970: 699)
        ) == nil)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: 1_000,
            now: Date(timeIntervalSince1970: 1_000)
        ) == BrewMDMEnrollmentAccessibility.expiredAnnouncement)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: 1_050,
            now: Date(timeIntervalSince1970: 1_000)
        ) == nil)
        #expect(model.enrollmentExpiryAnnouncement(
            expiresAt: 1_050,
            now: Date(timeIntervalSince1970: 1_001)
        ) == nil)
    }

    @Test("the refresh loop consumes the generated companion runtime cadence")
    @MainActor
    func refreshLoopUsesGeneratedCadence() async {
        let sleeper = SleepRecorder()
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            sleep: { try await sleeper.sleep(seconds: $0) }
        )

        await model.run()

        #expect(await sleeper.values == [
            BrewMDMStatusViewModel.statusRefreshIntervalSeconds,
        ])
        #expect(model.status == .enrolled)
    }

    @Test("projects check-in compliance and operation details from the XPC snapshot")
    @MainActor
    func rendersCompanionDetails() async throws {
        let operation = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(uuidString: "10000000-0000-4000-8000-000000000001")!,
            operation: .install,
            targetKind: .formula,
            targetIdentity: "example/tools/utility",
            state: .running,
            finishedAt: nil
        )
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .nonCompliant,
            activeOperation: operation,
            recentOperation: nil
        )
        let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))

        await model.refresh()

        #expect(model.status == .enrolled)
        #expect(model.snapshot?.lastCheckInAt == 1_785_751_800)
        #expect(model.snapshot?.compliance == .nonCompliant)
        #expect(model.snapshot?.activeOperation == operation)
        #expect(model.isDaemonReachable)
    }

    @Test("presents completed operation history and never invents a compliance reason")
    @MainActor
    func presentsHistoryAndComplianceWithoutGuessing() async throws {
        let completed = try BrewMDMDaemonOperationSummary(
            presentationID: UUID(uuidString: "10000000-0000-4000-8000-000000000002")!,
            operation: .install,
            targetKind: .formula,
            targetIdentity: "homebrew/core/git",
            state: .succeeded,
            finishedAt: 1_785_751_800
        )
        let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_810,
            compliance: .nonCompliant,
            activeOperation: nil,
            recentOperation: completed,
            operationHistory: [completed]
        )
        let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))

        await model.refresh()

        #expect(model.completedOperations == [completed])
        #expect(model.compliancePresentation == .needsAttention(reason: nil))
        #expect(model.cataloguePresentation == .unavailable(
            reason: "The daemon did not provide a policy-derived catalogue."
        ))
    }

    @Test("maps every server-supplied containment outcome to its frozen user-facing reason")
    @MainActor
    func mapsContainmentOutcomeReasons() async throws {
        let cases: [(HomebrewContainmentOutcomeV1, String)] = [
            (.policyUnavailableOrCorrupt, "The containment policy was unavailable or corrupt."),
            (.targetDenied, "The requested software was denied by policy."),
            (.predictionUnavailableOrAmbiguous, "The predicted changes were unavailable or ambiguous."),
            (.predictedMemberDenied, "A predicted change was denied by policy."),
            (.preStateChanged, "The software state changed before execution."),
            (.executedContained, "The operation completed within containment."),
            (.executedWithAdmittedDivergence, "The operation completed with admitted divergence."),
            (.executionFailedContained, "The operation failed but remained contained."),
            (.containmentBreach, "The operation breached containment."),
            (.containmentUnknown, "Containment could not be verified."),
        ]
        for (outcome, reason) in cases {
            let snapshot = try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: nil,
                compliance: .nonCompliant,
                complianceOutcome: outcome,
                activeOperation: nil,
                recentOperation: nil
            )
            let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))
            await model.refresh()
            #expect(model.compliancePresentation == .needsAttention(reason: reason))
        }
    }

    @Test("projects installed versions and retains app-local refresh transitions")
    @MainActor
    func projectsVersionsAndRetainsTransitions() async throws {
        let installed = try BrewMDMDaemonInstalledVersion(
            kind: .formula, identity: "homebrew/core/git", version: "2.47.0"
        )
        let enrolled = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: nil, compliance: .notEvaluated, activeOperation: nil,
            recentOperation: nil, installedVersions: [installed]
        )
        let compliant = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: nil, compliance: .compliant, activeOperation: nil,
            recentOperation: nil, installedVersions: [installed]
        )
        let model = BrewMDMStatusViewModel(client: SequencedStatusClient(responses: [
            .snapshot(enrolled), .snapshot(compliant), .unavailable, .snapshot(compliant),
        ]))

        await model.refresh()
        await model.refresh()
        await model.refresh()
        await model.refresh()

        #expect(model.installedVersionPresentation(for: CatalogueEntryV1(
            identity: "homebrew/core/git", kind: .formula, displayName: "Git", description: nil,
            homepage: nil, availableVersion: nil, required: false, selfInstallable: true,
            selfInstallUnavailableReason: nil
        )) == "2.47.0")
        #expect(model.statusTransitions.map(\.text) == [
            "Daemon reconnected", "Daemon disconnected", "Compliance: Compliant",
        ])
    }

    @Test("bounds app-local transition retention and UTF-8 text")
    @MainActor
    func boundsStatusTransitions() async throws {
        let baseline = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: nil, compliance: .notEvaluated, activeOperation: nil, recentOperation: nil
        )
        let responses: [SequencedStatusClient.Response] = [.snapshot(baseline)]
            + (try (1...Int(CompanionAppRuntimeLimitsV1.statusTransitionEntryCount + 1)).map { index in
                .snapshot(try BrewMDMDaemonStatusSnapshot.enrolled(
                    lastCheckInAt: nil,
                    compliance: index.isMultiple(of: 2) ? .notEvaluated : .compliant,
                    activeOperation: nil,
                    recentOperation: nil
                ))
            })
        let model = BrewMDMStatusViewModel(client: SequencedStatusClient(responses: responses))
        for _ in responses { await model.refresh() }

        #expect(model.statusTransitions.count == Int(CompanionAppRuntimeLimitsV1.statusTransitionEntryCount))
        #expect(Set(model.statusTransitions.map(\.id)).count == model.statusTransitions.count)
        #expect(BrewMDMStatusTransition(String(
            repeating: "é", count: Int(CompanionAppRuntimeLimitsV1.statusTransitionTextBytes)
        )) == nil)
    }

    @Test("presents the bounded awaiting approval fixture")
    @MainActor
    func rendersAwaitingApproval() async throws {
        let snapshot = try BrewMDMDaemonStatusSnapshot.awaitingApproval(
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            locatorCode: "01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: true
        )
        let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: snapshot))

        await model.refresh()

        #expect(model.status == .awaitingApproval(BrewMDMEnrollmentPresentation(
            locatorCode: "01HJKMNP",
            verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
            expiresAt: 1_785_751_800,
            locatorRotated: true
        )))
    }

    @Test("presents unavailable when the bounded status request fails")
    @MainActor
    func rendersUnavailable() async {
        let model = BrewMDMStatusViewModel(client: StatusClientFixture(snapshot: nil))

        await model.refresh()

        #expect(model.status == .unavailable)
        #expect(!model.isSnapshotStale)
        #expect(!model.isDaemonReachable)
        #expect(model.daemonConnection == .disconnected)
        #expect(model.compliancePresentation == .unavailable)
        #expect(model.completedOperations.isEmpty)
    }

    @Test("retains the last good snapshot as stale when the daemon becomes unavailable")
    @MainActor
    func retainsStaleSnapshotAfterFailedRefresh() async throws {
        let lastGood = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_800,
            compliance: .nonCompliant,
            activeOperation: nil,
            recentOperation: nil
        )
        let client = SequencedStatusClient(responses: [
            .snapshot(lastGood),
            .unavailable,
        ])
        let model = BrewMDMStatusViewModel(client: client)

        await model.refresh()
        await model.refresh()

        #expect(model.status == .unavailable)
        #expect(model.snapshot == lastGood)
        #expect(model.isSnapshotStale)
        #expect(!model.isDaemonReachable)
        #expect(model.daemonConnection == .disconnected)
        #expect(model.compliancePresentation == .needsAttention(reason: nil))
    }

    @Test("replaces a stale snapshot when the daemon becomes available again")
    @MainActor
    func replacesStaleSnapshotAfterRecovery() async throws {
        let lastGood = BrewMDMDaemonStatusSnapshot(state: .starting)
        let recovered = try BrewMDMDaemonStatusSnapshot.enrolled(
            lastCheckInAt: 1_785_751_900,
            compliance: .compliant,
            activeOperation: nil,
            recentOperation: nil
        )
        let client = SequencedStatusClient(responses: [
            .snapshot(lastGood),
            .unavailable,
            .snapshot(recovered),
        ])
        let model = BrewMDMStatusViewModel(client: client)

        await model.refresh()
        await model.refresh()
        await model.refresh()

        #expect(model.status == .enrolled)
        #expect(model.snapshot == recovered)
        #expect(!model.isSnapshotStale)
        #expect(model.isDaemonReachable)
        #expect(model.daemonConnection == .connected)
    }

    @Test("notifies only on observed enrollment approval and compliance transitions")
    @MainActor
    func notifiesOnTransitions() async throws {
        let notifications = NotificationRecorder()
        let gate = RefreshGate()
        let model = BrewMDMStatusViewModel(
            client: GatedStatusClient(gate: gate),
            notifications: notifications
        )

        let first = Task { await model.refresh() }
        await gate.waitForRequestCount(1)
        await gate.resume(
            request: 0,
            with: try BrewMDMDaemonStatusSnapshot.awaitingApproval(
                verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
                locatorCode: "01HJKMNP",
                expiresAt: 1_785_751_800,
                locatorRotated: false
            )
        )
        await first.value
        #expect(await notifications.values.isEmpty)

        let second = Task { await model.refresh() }
        await gate.waitForRequestCount(2)
        await gate.resume(
            request: 1,
            with: try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: 1_785_751_810,
                compliance: .compliant,
                activeOperation: nil,
                recentOperation: nil
            )
        )
        await second.value

        let third = Task { await model.refresh() }
        await gate.waitForRequestCount(3)
        await gate.resume(
            request: 2,
            with: try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: 1_785_751_820,
                compliance: .nonCompliant,
                activeOperation: nil,
                recentOperation: nil
            )
        )
        await third.value

        let fourth = Task { await model.refresh() }
        await gate.waitForRequestCount(4)
        await gate.resume(
            request: 3,
            with: try BrewMDMDaemonStatusSnapshot.enrolled(
                lastCheckInAt: 1_785_751_830,
                compliance: .compliant,
                activeOperation: nil,
                recentOperation: nil
            )
        )
        await fourth.value

        #expect(await notifications.values == [
            BrewMDMCompanionNotification(
                title: "Enrollment approved",
                body: "This Mac is now enrolled with BrewMDM.",
                identifier: "device-state.enrolled"
            ),
            BrewMDMCompanionNotification(
                title: "Compliance changed",
                body: "This Mac now needs attention.",
                identifier: "device-state.non-compliant"
            ),
            BrewMDMCompanionNotification(
                title: "Compliance changed",
                body: "This Mac is compliant again.",
                identifier: "device-state.compliant"
            ),
        ])
    }

    @Test("notifies once when the installed agent package version changes")
    @MainActor
    func notifiesOnAppliedAgentUpdate() async {
        let notifications = NotificationRecorder()
        var recordedVersion: String?
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            notifications: notifications,
            installedAgentVersion: { "0.3.40-wave67.abcdef0" },
            previousAgentVersion: { "0.3.39-wave66.1234567" },
            recordAgentVersion: { recordedVersion = $0 }
        )

        await model.refresh()
        await model.refresh()

        #expect(recordedVersion == "0.3.40-wave67.abcdef0")
        #expect(await notifications.values == [
            .init(
                category: .updates,
                title: "BrewMDM updated",
                body: "The agent was updated from 0.3.39-wave66.1234567 to 0.3.40-wave67.abcdef0."
            ),
        ])
    }

    @Test("keeps the latest refresh active and ignores an older completion")
    @MainActor
    func fencesOverlappingRefreshes() async {
        let gate = RefreshGate()
        let model = BrewMDMStatusViewModel(client: GatedStatusClient(gate: gate))

        let first = Task { await model.refresh() }
        await gate.waitForRequestCount(1)
        let second = Task { await model.refresh() }
        await gate.waitForRequestCount(2)

        await gate.resume(request: 0, with: BrewMDMDaemonStatusSnapshot(state: .starting))
        await first.value

        #expect(model.isRefreshing)
        #expect(model.status == .unavailable)

        await gate.resume(request: 1, with: BrewMDMDaemonStatusSnapshot(state: .enrolled))
        await second.value

        #expect(!model.isRefreshing)
        #expect(model.status == .enrolled)
    }

    @Test("does not let a stale refresh overwrite the newest status")
    @MainActor
    func ignoresStaleRefreshResult() async {
        let gate = RefreshGate()
        let model = BrewMDMStatusViewModel(client: GatedStatusClient(gate: gate))

        let first = Task { await model.refresh() }
        await gate.waitForRequestCount(1)
        let second = Task { await model.refresh() }
        await gate.waitForRequestCount(2)

        await gate.resume(request: 1, with: BrewMDMDaemonStatusSnapshot(state: .enrolled))
        await second.value
        await gate.resume(request: 0, with: BrewMDMDaemonStatusSnapshot(state: .failedClosed))
        await first.value

        #expect(!model.isRefreshing)
        #expect(model.status == .enrolled)
    }

    @Test("a stale request notification cannot republish an older catalogue")
    @MainActor
    func fencesCatalogueAfterAwaitedRequestNotification() async throws {
        let pending = Self.catalogueRequest(
            requestID: "20000000-0000-4000-8000-000000000002",
            state: .pending
        )
        let approved = Self.catalogueRequest(
            requestID: pending.requestId,
            state: .approved
        )
        let entry = Self.catalogueEntry()
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [entry],
                requests: [pending],
                justificationUTF8BytesMaximum:
                    UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: pending
        )
        let statusGate = RefreshGate()
        let notificationGate = GatedNotificationDelivery()
        let model = BrewMDMStatusViewModel(
            client: GatedStatusClient(gate: statusGate),
            catalogueClient: catalogue,
            notifications: notificationGate
        )

        let seed = Task { await model.refresh() }
        await statusGate.waitForRequestCount(1)
        await statusGate.resume(
            request: 0,
            with: BrewMDMDaemonStatusSnapshot(state: .enrolled)
        )
        await seed.value
        await catalogue.setSnapshot(try BrewMDMDaemonCatalogueSnapshot(
            entries: [entry],
            requests: [approved],
            justificationUTF8BytesMaximum:
                UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
        ))

        let stale = Task { await model.refresh() }
        await statusGate.waitForRequestCount(2)
        await statusGate.resume(
            request: 1,
            with: BrewMDMDaemonStatusSnapshot(state: .enrolled)
        )
        await notificationGate.waitForDeliveryCount(1)

        let current = Task { await model.refresh() }
        await statusGate.waitForRequestCount(3)
        await statusGate.resume(
            request: 2,
            with: BrewMDMDaemonStatusSnapshot(state: .starting)
        )
        await current.value
        let unavailable = BrewMDMCataloguePresentation.unavailable(
            reason: "The catalogue becomes available after enrollment."
        )
        #expect(model.cataloguePresentation == unavailable)

        await notificationGate.resumeDelivery()
        await stale.value

        #expect(model.cataloguePresentation == unavailable)
    }

    @Test("overlapping enrolled refreshes do not duplicate a request outcome notification")
    @MainActor
    func deduplicatesRequestOutcomeAcrossOverlappingEnrolledRefreshes() async throws {
        let pending = Self.catalogueRequest(
            requestID: "20000000-0000-4000-8000-000000000002",
            state: .pending
        )
        let approved = Self.catalogueRequest(
            requestID: pending.requestId,
            state: .approved
        )
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [],
                requests: [pending],
                justificationUTF8BytesMaximum:
                    UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: pending
        )
        let statusGate = RefreshGate()
        let notificationGate = FirstNotificationDeliveryGate()
        let model = BrewMDMStatusViewModel(
            client: GatedStatusClient(gate: statusGate),
            catalogueClient: catalogue,
            notifications: notificationGate
        )

        let seed = Task { await model.refresh() }
        await statusGate.waitForRequestCount(1)
        await statusGate.resume(
            request: 0,
            with: BrewMDMDaemonStatusSnapshot(state: .enrolled)
        )
        await seed.value
        await catalogue.setSnapshot(try BrewMDMDaemonCatalogueSnapshot(
            entries: [],
            requests: [approved],
            justificationUTF8BytesMaximum:
                UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
        ))

        let first = Task { await model.refresh() }
        await statusGate.waitForRequestCount(2)
        await statusGate.resume(
            request: 1,
            with: BrewMDMDaemonStatusSnapshot(state: .enrolled)
        )
        await notificationGate.waitForDeliveryCount(1)

        let second = Task { await model.refresh() }
        await statusGate.waitForRequestCount(3)
        await statusGate.resume(
            request: 2,
            with: BrewMDMDaemonStatusSnapshot(state: .enrolled)
        )
        await second.value

        let delivered = await notificationGate.values
        #expect(delivered == [
            BrewMDMCompanionNotification(
                category: .requests,
                title: "Software request approved",
                body: "homebrew/core/tree was approved. You can install it from Catalogue.",
                identifier: "software-approval.\(approved.requestId)"
            ),
        ])

        await notificationGate.resumeFirstDelivery()
        await first.value
    }

    @Test("a stale status notification cannot re-enter catalogue loading")
    @MainActor
    func fencesCatalogueAfterAwaitedStatusNotification() async throws {
        let statusGate = RefreshGate()
        let notificationGate = GatedNotificationDelivery()
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [],
                requests: [],
                justificationUTF8BytesMaximum:
                    UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: Self.catalogueRequest(
                requestID: "20000000-0000-4000-8000-000000000002",
                state: .pending
            )
        )
        let model = BrewMDMStatusViewModel(
            client: GatedStatusClient(gate: statusGate),
            catalogueClient: catalogue,
            notifications: notificationGate
        )

        let seed = Task { await model.refresh() }
        await statusGate.waitForRequestCount(1)
        await statusGate.resume(
            request: 0,
            with: try BrewMDMDaemonStatusSnapshot.awaitingApproval(
                verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP",
                locatorCode: "01HJKMNP",
                expiresAt: 1_785_751_800,
                locatorRotated: false
            )
        )
        await seed.value

        let stale = Task { await model.refresh() }
        await statusGate.waitForRequestCount(2)
        await statusGate.resume(
            request: 1,
            with: BrewMDMDaemonStatusSnapshot(state: .enrolled)
        )
        await notificationGate.waitForDeliveryCount(1)

        let current = Task { await model.refresh() }
        await statusGate.waitForRequestCount(3)
        await statusGate.resume(
            request: 2,
            with: BrewMDMDaemonStatusSnapshot(state: .starting)
        )
        await current.value
        let unavailable = BrewMDMCataloguePresentation.unavailable(
            reason: "The catalogue becomes available after enrollment."
        )
        #expect(model.cataloguePresentation == unavailable)

        await notificationGate.resumeDelivery()
        await stale.value

        #expect(model.cataloguePresentation == unavailable)
    }

    @Test("posts each Homebrew install and software request result once", arguments: [true, false])
    @MainActor
    func homebrewResultAnnouncements(succeeds: Bool) async throws {
        let entry = Self.catalogueEntry()
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [entry], requests: [],
                justificationUTF8BytesMaximum: UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: Self.catalogueRequest(
                requestID: "20000000-0000-4000-8000-000000000002", state: .pending
            ),
            requestError: succeeds ? nil : .denied
        )
        let installs = succeeds
            ? SelfInstallClientRecorder(result: UUID())
            : SelfInstallClientRecorder(error: .connectionUnavailable)
        var announcements: [String] = []
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)),
            catalogueClient: catalogue,
            selfInstallClient: installs,
            postResultAnnouncement: { announcements.append($0) },
            installedAgentVersion: { nil }
        )

        await model.refresh()
        #expect(announcements.isEmpty)
        await model.install(entry)
        let install = succeeds
            ? "Install requested."
            : "Install request failed. The install request could not be completed through the local daemon."
        #expect(announcements == [install], "User-triggered install result did not post exactly once")

        await model.requestCatalogueItem(kind: .formula, identity: entry.identity, justification: "Example")
        let request = succeeds
            ? "Software request submitted."
            : "Software request failed. The software request was denied before it was submitted."
        #expect(announcements == [install, request])
        await model.refresh()
        model.dismissCatalogueActionMessage()
        #expect(announcements == [install, request])

        // Two explicit attempts may legitimately have identical result text.
        await model.requestCatalogueItem(kind: .formula, identity: entry.identity, justification: "Example")
        #expect(announcements == [install, request, request])
    }

    @Test("browses the daemon catalogue and asks the server to install a formula")
    @MainActor
    func browsesAndSelfInstallsThroughDaemonClients() async throws {
        let operationID = UUID(uuidString: "50000000-0000-4000-8000-000000000005")!
        let entry = Self.catalogueEntry()
        let request = Self.catalogueRequest(
            requestID: "20000000-0000-4000-8000-000000000002",
            state: .pending
        )
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [entry],
                requests: [request],
                justificationUTF8BytesMaximum:
                    UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: request
        )
        let installs = SelfInstallClientRecorder(result: operationID)
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            catalogueClient: catalogue,
            selfInstallClient: installs
        )

        await model.refresh()
        #expect(model.cataloguePresentation == .available(
            entries: [entry],
            requests: [request],
            justificationUTF8BytesMaximum:
                UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
        ))

        await model.install(entry)

        #expect(await installs.values == [SelfInstallIntent(
            packageKind: .formula,
            packageIdentity: "homebrew/core/tree"
        )])
        #expect(
            model.catalogueActionMessage
                == BrewMDMCatalogueActionPresentation(
                    action: .selfInstall,
                    outcome: .success,
                    message: "Install requested."
                )
        )
        #expect(!model.isCatalogueActionRunning)
    }

    @Test("keeps a self-install failure visible until the user dismisses it")
    @MainActor
    func persistsSelfInstallFailureUntilDismissed() async {
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            selfInstallClient: SelfInstallClientRecorder(error: .connectionUnavailable)
        )

        await model.install(Self.catalogueEntry())

        let failure = BrewMDMCatalogueActionPresentation(
            action: .selfInstall,
            outcome: .failure,
            message: "The install request could not be completed through the local daemon."
        )
        #expect(model.catalogueActionMessage == failure)

        await model.refresh()

        #expect(model.catalogueActionMessage == failure)
        model.dismissCatalogueActionMessage()
        #expect(model.catalogueActionMessage == nil)
    }

    @Test("surfaces the catalogue daemon's bounded HTTP failure reason")
    @MainActor
    func surfacesCatalogueHTTPFailureReason() async throws {
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [],
                requests: [],
                justificationUTF8BytesMaximum:
                    UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: Self.catalogueRequest(
                requestID: "20000000-0000-4000-8000-000000000002",
                state: .pending
            ),
            catalogueError: .unavailable(.httpStatus(503))
        )
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            catalogueClient: catalogue
        )

        await model.refresh()

        #expect(model.cataloguePresentation == .unavailable(
            reason: "The authorised catalogue could not be loaded: the server returned HTTP status 503."
        ))
    }

    @Test("reuses only a fresh validated catalogue response and labels its counts stale")
    @MainActor
    func cachesCatalogueCountsUntilExpiry() async throws {
        let clock = TestDateClock(Date(timeIntervalSince1970: 1_000))
        let entry = Self.catalogueEntry()
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [entry],
                requests: [],
                justificationUTF8BytesMaximum: UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: Self.catalogueRequest(requestID: "request", state: .pending)
        )
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)),
            catalogueClient: catalogue,
            now: { clock.value() }
        )

        await model.refresh()
        #expect(model.catalogueCounts == BrewMDMCatalogueCountsPresentation(
            available: 1, installed: nil, isStale: false
        ))

        await catalogue.setCatalogueError(.unavailable(.transportFailure))
        clock.advance(by: CompanionAppRuntimeLimitsV1.catalogueSnapshotCacheMaxAgeSeconds)
        await model.refresh()
        #expect(model.catalogueCounts == BrewMDMCatalogueCountsPresentation(
            available: 1, installed: nil, isStale: true
        ))

        clock.advance(by: 1)
        await model.refresh()
        #expect(model.catalogueCounts == nil)
        #expect(model.cataloguePresentation == BrewMDMCataloguePresentation.unavailable(
            reason: "The authorised catalogue could not be loaded: the daemon could not reach the server."
        ))
    }

    @Test("a new connection cannot restore an earlier catalogue after status was lost", arguments: [true, false])
    @MainActor
    func catalogueExpiresWithDaemonStatus(disconnected: Bool) async throws {
        let enrolled = BrewMDMDaemonStatusSnapshot(state: .enrolled)
        let client = SequencedStatusClient(responses: [
            .snapshot(enrolled),
            disconnected ? .unavailable : .snapshot(BrewMDMDaemonStatusSnapshot(state: .notConfigured)),
            .snapshot(enrolled),
        ])
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [Self.catalogueEntry()],
                requests: [],
                justificationUTF8BytesMaximum: UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: Self.catalogueRequest(requestID: "request", state: .pending)
        )
        let model = BrewMDMStatusViewModel(
            client: client, catalogueClient: catalogue,
            now: { Date(timeIntervalSince1970: 1_000) }, installedAgentVersion: { nil }
        )

        await model.refresh()
        try #require(model.catalogueCounts?.available == 1)
        await model.refresh()
        #expect(model.catalogueCounts == nil)

        await catalogue.setCatalogueError(.unavailable(.transportFailure))
        await model.refresh()
        #expect(model.status == .enrolled)
        #expect(model.catalogueCounts == nil)
        if case .available = model.cataloguePresentation {
            Issue.record("The previous catalogue returned without a successful catalogue read")
        }
    }

    @Test("invalidates a cached catalogue when the wall clock moves backwards")
    @MainActor
    func invalidatesCatalogueCacheAfterClockRollback() async throws {
        let clock = TestDateClock(Date(timeIntervalSince1970: 1_000))
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [Self.catalogueEntry()],
                requests: [],
                justificationUTF8BytesMaximum: UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: Self.catalogueRequest(requestID: "request", state: .pending)
        )
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)),
            catalogueClient: catalogue,
            now: { clock.value() }
        )

        await model.refresh()
        await catalogue.setCatalogueError(.unavailable(.transportFailure))
        clock.advance(by: -1)
        await model.refresh()

        #expect(model.catalogueCounts == nil)
        #expect(model.cataloguePresentation == BrewMDMCataloguePresentation.unavailable(
            reason: "The authorised catalogue could not be loaded: the daemon could not reach the server."
        ))
    }

    @Test("keeps casks fail closed before invoking any install client")
    @MainActor
    func keepsCaskSelfInstallFailClosed() async {
        let installs = SelfInstallClientRecorder(result: UUID())
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            selfInstallClient: installs
        )
        let cask = Self.catalogueEntry(
            kind: .cask,
            selfInstallable: false,
            unavailableReason: "Cask self-install is unavailable."
        )

        await model.install(cask)

        #expect(await installs.values.isEmpty)
        #expect(model.catalogueActionMessage == BrewMDMCatalogueActionPresentation(
            action: .selfInstall,
            outcome: .failure,
            message: "Cask self-install is unavailable."
        ))
    }

    @Test("submits a software request and notifies on its server-owned outcome")
    @MainActor
    func submitsAndObservesCatalogueRequest() async throws {
        let pending = Self.catalogueRequest(
            requestID: "20000000-0000-4000-8000-000000000002",
            state: .pending
        )
        let approved = Self.catalogueRequest(
            requestID: pending.requestId,
            state: .approved
        )
        let created = Self.catalogueRequest(
            requestID: "30000000-0000-4000-8000-000000000003",
            state: .pending,
            identity: "homebrew/core/jq"
        )
        let entry = Self.catalogueEntry()
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [entry],
                requests: [pending],
                justificationUTF8BytesMaximum:
                    UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: created
        )
        let notifications = NotificationRecorder()
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            catalogueClient: catalogue,
            notifications: notifications
        )

        await model.refresh()
        await catalogue.setSnapshot(try BrewMDMDaemonCatalogueSnapshot(
            entries: [entry],
            requests: [approved],
            justificationUTF8BytesMaximum:
                UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
        ))
        await model.refresh()

        #expect(await notifications.values == [
            BrewMDMCompanionNotification(
                category: .requests,
                title: "Software request approved",
                body: "homebrew/core/tree was approved. You can install it from Catalogue.",
                identifier: "software-approval.\(approved.requestId)"
            ),
        ])

        await model.requestCatalogueItem(
            kind: .formula,
            identity: "homebrew/core/jq",
            justification: "Needed to process JSON."
        )

        #expect(await catalogue.requestIntents() == [CatalogueRequestIntent(
            kind: .formula,
            identity: "homebrew/core/jq",
            justification: "Needed to process JSON."
        )])
        #expect(model.catalogueActionMessage == BrewMDMCatalogueActionPresentation(
            action: .softwareRequest,
            outcome: .success,
            message: "Request submitted."
        ))
        #expect(model.cataloguePresentation == .available(
            entries: [entry],
            requests: [created, approved],
            justificationUTF8BytesMaximum:
                UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
        ))
    }

    @Test("uses the exact request outcome notification copy and keeps pending silent")
    @MainActor
    func mapsRequestOutcomeNotifications() {
        let approved = Self.catalogueRequest(
            requestID: "10000000-0000-4000-8000-000000000001",
            state: .approved
        )
        let rejectedWithReason = Self.catalogueRequest(
            requestID: "20000000-0000-4000-8000-000000000002",
            state: .rejected,
            rejectionReason: "Not approved for this team."
        )
        let rejectedWithoutReason = Self.catalogueRequest(
            requestID: "30000000-0000-4000-8000-000000000003",
            state: .rejected
        )
        let withdrawn = Self.catalogueRequest(
            requestID: "40000000-0000-4000-8000-000000000004",
            state: .withdrawn
        )
        let pending = Self.catalogueRequest(
            requestID: "50000000-0000-4000-8000-000000000005",
            state: .pending
        )

        #expect(BrewMDMStatusViewModel.requestNotification(for: approved) == .init(
            category: .requests,
            title: "Software request approved",
            body: "homebrew/core/tree was approved. You can install it from Catalogue.",
            identifier: "software-approval.\(approved.requestId)"
        ))
        #expect(BrewMDMStatusViewModel.requestNotification(for: rejectedWithReason) == .init(
            category: .requests,
            title: "Software request rejected",
            body: "homebrew/core/tree was rejected: Not approved for this team."
        ))
        #expect(BrewMDMStatusViewModel.requestNotification(for: rejectedWithoutReason) == .init(
            category: .requests,
            title: "Software request rejected",
            body: "homebrew/core/tree was rejected."
        ))
        #expect(BrewMDMStatusViewModel.requestNotification(for: withdrawn) == .init(
            category: .requests,
            title: "Software request withdrawn",
            body: "homebrew/core/tree was withdrawn before it was decided."
        ))
        #expect(BrewMDMStatusViewModel.requestNotification(for: pending) == nil)
    }

    @Test("presents a catalogue request failure with its cause and a failure outcome")
    @MainActor
    func presentsCatalogueRequestFailureCause() async throws {
        let catalogue = CatalogueClientFixture(
            snapshot: try BrewMDMDaemonCatalogueSnapshot(
                entries: [],
                requests: [],
                justificationUTF8BytesMaximum:
                    UInt64(CatalogueLimitsV1.justificationUtf8BytesMaximum)
            ),
            createdRequest: Self.catalogueRequest(
                requestID: "20000000-0000-4000-8000-000000000002",
                state: .pending
            ),
            requestError: .denied
        )
        let model = BrewMDMStatusViewModel(
            client: StatusClientFixture(
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            ),
            catalogueClient: catalogue
        )

        await model.requestCatalogueItem(
            kind: .formula,
            identity: "homebrew/core/jq",
            justification: "Needed to process JSON."
        )

        #expect(model.catalogueActionMessage == BrewMDMCatalogueActionPresentation(
            action: .softwareRequest,
            outcome: .failure,
            message: "The software request was denied before it was submitted."
        ))
    }

    @Test("pins the status client to the daemon identity after validating the app identity")
    func makesLaunchConfiguration() throws {
        let configuration = try BrewMDMAppLaunchConfiguration.make(
            signingInfo: SigningInfoFixture(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: BrewMDMExecutableContract.appBundleIdentifier
            )
        )

        #expect(configuration.machServiceName.rawValue == BrewMDMDaemonStatusContract.machServiceName)
        #expect(configuration.daemonIdentity.bundleIdentifier == BrewMDMExecutableContract.daemonBundleIdentifier)
    }

    @Test("refuses an app bundle identity other than the signed companion")
    func rejectsUnexpectedAppIdentity() {
        #expect(throws: BrewMDMAppLaunchError.unexpectedSelfIdentifier) {
            try BrewMDMAppLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(
                    teamIdentifier: "ABCDE12345",
                    bundleIdentifier: BrewMDMExecutableContract.appBundleIdentifier + ".unexpected"
                )
            )
        }
    }

    private static func catalogueEntry(
        kind: CataloguePackageKindV1 = .formula,
        selfInstallable: Bool = true,
        unavailableReason: String? = nil
    ) -> CatalogueEntryV1 {
        CatalogueEntryV1(
            identity: "homebrew/core/tree",
            kind: kind,
            displayName: "tree",
            description: "Display directories as trees.",
            homepage: nil,
            availableVersion: "2.2.1",
            required: false,
            selfInstallable: selfInstallable,
            selfInstallUnavailableReason: unavailableReason
        )
    }

    private static func catalogueRequest(
        requestID: String,
        state: CatalogueRequestStateV1,
        identity: String = "homebrew/core/tree",
        rejectionReason: String? = nil
    ) -> CatalogueRequestV1 {
        CatalogueRequestV1(
            requestId: requestID,
            kind: .formula,
            identity: identity,
            creator: .deviceSelfService(
                deviceId: "40000000-0000-4000-8000-000000000004",
                localUser: CatalogueLocalMacOSUserV1(uid: 502, auditSessionId: 77)
            ),
            justification: "Needed for local development.",
            state: state,
            createdAt: 1_700_000_000,
            stateChangedAt: state == .pending ? 1_700_000_000 : 1_700_000_100,
            stateChangedByUserId:
                state == .approved ? "60000000-0000-4000-8000-000000000006" : nil,
            rejectionReason: rejectionReason,
            proposedPolicyRevisionId:
                state == .approved ? "70000000-0000-4000-8000-000000000007" : nil
        )
    }
}

// Comparator only: exercise the unmodified model with no accessibility result output.
// The fix supplies the real injection point without changing the test calls.
extension BrewMDMStatusViewModel {
    convenience init(
        client: any BrewMDMDaemonStatusRequesting,
        catalogueClient: (any BrewMDMDaemonCatalogueRequesting)? = nil,
        selfInstallClient: (any BrewMDMDaemonSelfInstallRequesting)? = nil,
        postResultAnnouncement: @escaping @MainActor (String) -> Void,
        now: @escaping @Sendable () -> Date = Date.init,
        installedAgentVersion: @escaping () -> String? = { nil }
    ) {
        self.init(
            client: client,
            catalogueClient: catalogueClient,
            selfInstallClient: selfInstallClient,
            now: now,
            installedAgentVersion: installedAgentVersion
        )
    }
}

private struct StatusClientFixture: BrewMDMDaemonStatusRequesting {
    let snapshot: BrewMDMDaemonStatusSnapshot?

    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        guard let snapshot else {
            throw BrewMDMDaemonStatusClientError.connectionUnavailable
        }
        return snapshot
    }
}

private struct NativeUpdatesStatusClient: BrewMDMDaemonStatusRequesting,
    BrewMDMPendingNativeUpdatesRequesting
{
    let snapshot: BrewMDMDaemonStatusSnapshot

    func status() async throws -> BrewMDMDaemonStatusSnapshot { snapshot }

    func pendingNativeUpdates() async throws -> PendingNativeUpdatesResponseV1 {
        throw BrewMDMDaemonStatusClientError.connectionUnavailable
    }
}

private actor SequencedStatusClient: BrewMDMDaemonStatusRequesting {
    enum Response: Sendable {
        case snapshot(BrewMDMDaemonStatusSnapshot)
        case unavailable
    }

    private var responses: [Response]

    init(responses: [Response]) {
        self.responses = responses
    }

    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        guard !responses.isEmpty else {
            throw BrewMDMDaemonStatusClientError.connectionUnavailable
        }
        switch responses.removeFirst() {
        case .snapshot(let snapshot):
            return snapshot
        case .unavailable:
            throw BrewMDMDaemonStatusClientError.connectionUnavailable
        }
    }
}

private struct GatedStatusClient: BrewMDMDaemonStatusRequesting {
    let gate: RefreshGate

    func status() async throws -> BrewMDMDaemonStatusSnapshot {
        await gate.request()
    }
}

private actor CatalogueClientFixture: BrewMDMDaemonCatalogueRequesting {
    private var snapshot: BrewMDMDaemonCatalogueSnapshot
    private let createdRequest: CatalogueRequestV1
    private var catalogueError: BrewMDMDaemonCatalogueClientError?
    private let requestError: BrewMDMDaemonCatalogueClientError?
    private var intents: [CatalogueRequestIntent] = []

    init(
        snapshot: BrewMDMDaemonCatalogueSnapshot,
        createdRequest: CatalogueRequestV1,
        catalogueError: BrewMDMDaemonCatalogueClientError? = nil,
        requestError: BrewMDMDaemonCatalogueClientError? = nil
    ) {
        self.snapshot = snapshot
        self.createdRequest = createdRequest
        self.catalogueError = catalogueError
        self.requestError = requestError
    }

    func catalogue() async throws -> BrewMDMDaemonCatalogueSnapshot {
        if let catalogueError { throw catalogueError }
        return snapshot
    }

    func requestCatalogueItem(
        packageKind: CataloguePackageKindV1,
        packageIdentity: String,
        justification: String
    ) async throws -> CatalogueRequestV1 {
        intents.append(CatalogueRequestIntent(
            kind: packageKind,
            identity: packageIdentity,
            justification: justification
        ))
        if let requestError { throw requestError }
        return createdRequest
    }

    func setSnapshot(_ value: BrewMDMDaemonCatalogueSnapshot) {
        snapshot = value
    }

    func setCatalogueError(_ value: BrewMDMDaemonCatalogueClientError?) {
        catalogueError = value
    }

    func requestIntents() -> [CatalogueRequestIntent] { intents }
}

private final class TestDateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    func value() -> Date { lock.withLock { date } }

    func advance(by seconds: Int) {
        lock.withLock { date = date.addingTimeInterval(TimeInterval(seconds)) }
    }
}

private struct CatalogueRequestIntent: Equatable, Sendable {
    let kind: CataloguePackageKindV1
    let identity: String
    let justification: String
}

private actor SelfInstallClientRecorder: BrewMDMDaemonSelfInstallRequesting {
    private let result: Result<UUID, BrewMDMDaemonSelfInstallClientError>
    private(set) var values: [SelfInstallIntent] = []

    init(result: UUID) {
        self.result = .success(result)
    }

    init(error: BrewMDMDaemonSelfInstallClientError) {
        self.result = .failure(error)
    }

    func selfInstall(
        packageKind: HomebrewPackageKindV1,
        packageIdentity: String
    ) async throws -> UUID {
        values.append(SelfInstallIntent(
            packageKind: packageKind,
            packageIdentity: packageIdentity
        ))
        return try result.get()
    }
}

private struct SelfInstallIntent: Equatable, Sendable {
    let packageKind: HomebrewPackageKindV1
    let packageIdentity: String
}

private actor RefreshGate {
    private var nextRequest = 0
    private var pending: [Int: CheckedContinuation<BrewMDMDaemonStatusSnapshot, Never>] = [:]
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []

    func request() async -> BrewMDMDaemonStatusSnapshot {
        let request = nextRequest
        nextRequest += 1
        return await withCheckedContinuation { continuation in
            pending[request] = continuation
            let waiters = requestWaiters
            requestWaiters = []
            waiters.forEach { $0.resume() }
        }
    }

    func waitForRequestCount(_ count: Int) async {
        guard nextRequest < count else { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }

    func resume(request: Int, with snapshot: BrewMDMDaemonStatusSnapshot) {
        pending.removeValue(forKey: request)?.resume(returning: snapshot)
    }
}

private actor NotificationRecorder: BrewMDMNotificationDelivering {
    private(set) var values: [BrewMDMCompanionNotification] = []
    private(set) var prepareCount = 0

    func prepare() async {
        prepareCount += 1
    }

    func deliver(_ notification: BrewMDMCompanionNotification) async {
        values.append(notification)
    }
}

private actor GatedNotificationDelivery: BrewMDMNotificationDelivering {
    private var deliveryCount = 0
    private var deliveryContinuation: CheckedContinuation<Void, Never>?
    private var deliveryWaiters: [CheckedContinuation<Void, Never>] = []

    func prepare() async {}

    func deliver(_: BrewMDMCompanionNotification) async {
        deliveryCount += 1
        let waiters = deliveryWaiters
        deliveryWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { deliveryContinuation = $0 }
    }

    func waitForDeliveryCount(_ count: Int) async {
        guard deliveryCount < count else { return }
        await withCheckedContinuation { deliveryWaiters.append($0) }
    }

    func resumeDelivery() {
        deliveryContinuation?.resume()
        deliveryContinuation = nil
    }
}

private actor FirstNotificationDeliveryGate: BrewMDMNotificationDelivering {
    private(set) var values: [BrewMDMCompanionNotification] = []
    private var firstDeliveryContinuation: CheckedContinuation<Void, Never>?
    private var deliveryWaiters: [CheckedContinuation<Void, Never>] = []

    func prepare() async {}

    func deliver(_ notification: BrewMDMCompanionNotification) async {
        values.append(notification)
        let waiters = deliveryWaiters
        deliveryWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
        guard values.count == 1 else { return }
        await withCheckedContinuation { firstDeliveryContinuation = $0 }
    }

    func waitForDeliveryCount(_ count: Int) async {
        guard values.count < count else { return }
        await withCheckedContinuation { deliveryWaiters.append($0) }
    }

    func resumeFirstDelivery() {
        firstDeliveryContinuation?.resume()
        firstDeliveryContinuation = nil
    }
}

private actor SleepRecorder {
    private(set) var values: [UInt64] = []

    func sleep(seconds: UInt64) throws {
        values.append(seconds)
        throw CancellationError()
    }
}

private struct SigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    let teamIdentifier: String
    let bundleIdentifier: String

    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo {
        BrewMDMSelfSigningInfo(
            teamIdentifier: teamIdentifier,
            bundleIdentifier: bundleIdentifier
        )
    }
}
