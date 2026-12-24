import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMMacOSProcess

@Suite("Upgrade safety deferral end-to-end integration")
struct UpgradeSafetyIntegrationTests {
    @Test("AC1: running blocking process defers, reports deferral, and later converges when blocker closes")
    func blockingProcessDefersThenConverges() async throws {
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: 1_800_086_400,
            initialNow: 1_800_000_000,
            initialRunning: ["com.example.FixtureEditor"]
        )
        defer { harness.cleanup() }

        // Cycle 1: offer arrives while blocking process is running -> defers before acceptStart or brew.
        let first = await harness.worker.runCycle()
        #expect(first == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.executor.executionCount == 0)
        #expect(await harness.operationServer.startCount == 0)

        let reportedAfterFirst = await harness.statusServer.statuses()
        try #require(reportedAfterFirst.map(\.state) == [.evaluating, .deferredBlockingProcess])
        try #require(reportedAfterFirst.map(\.sequence) == [0, 1])
        #expect(reportedAfterFirst[1].deferralCount == 1)
        #expect(reportedAfterFirst[1].observedBlockingProcesses == [
            UpgradeSafetyObservedBlockingProcessV1(value: "com.example.FixtureEditor"),
        ])
        #expect(reportedAfterFirst[1].nextEvaluationAt == 1_800_000_060)
        #expect(reportedAfterFirst[1].notificationGraceStartedAt == nil)

        // Companion projection exposes the active deferral.
        let projections = await harness.upgradeSafety.companionProjections()
        try #require(projections.count == 1)
        #expect(projections[0].state == .deferredBlockingProcess)
        #expect(projections[0].deferralCount == 1)
        #expect(projections[0].observedBlockingProcessCount == 1)

        // Cycle 2 before retry cadence: stays deferred without spamming the control plane.
        harness.clock.set(1_800_000_030)
        let early = await harness.worker.runCycle()
        #expect(early == .recoveryRetry(afterSeconds: 30))
        #expect(await harness.statusServer.statuses().count == 2)
        #expect(await harness.executor.executionCount == 0)

        // Cycle 3 after cadence with blocker closed: evaluates -> ready -> acceptStart -> started -> converges.
        harness.detector.setRunning([])
        harness.clock.set(1_800_000_060)
        let converged = await harness.worker.runCycle()
        #expect(converged == .immediateRepoll)
        #expect(await harness.executor.executionCount == 1)
        #expect(await harness.operationServer.startCount == 1)

        let allStatuses = await harness.statusServer.statuses()
        try #require(allStatuses.map(\.state) == [
            .evaluating, .deferredBlockingProcess, .evaluating, .ready, .started,
        ])
        try #require(allStatuses.map(\.sequence) == [0, 1, 2, 3, 4])
        #expect(allStatuses[4].operationStartReceiptAcceptedAt == 1_800_000_060)
        #expect(allStatuses[4].deadlineDisposition == .notReached)
        #expect(allStatuses[4].observedBlockingProcesses == [])
        #expect(await harness.upgradeSafety.companionProjections().isEmpty)
    }

    @Test("AC1: quiet hours defers with null wire nextEvaluationAt and converges when quiet hours end")
    func quietHoursDeferralUsesNullWireNextEvaluationAndConverges() async throws {
        // 1_800_000_000 -> check UTC minute via UpgradeSafetyTimeZoneClock; make quiet hours cover it.
        let startTime: UInt64 = 1_800_000_000
        let minute = try #require(
            UpgradeSafetyTimeZoneClock.minuteOfDay(at: startTime, timeZoneIdentifier: "Etc/UTC")
        )
        let quietEnd = (minute + 1) % 1_440
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: startTime + 86_400,
            quietHours: EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours(
                startMinute: minute,
                endMinute: quietEnd,
                timeZone: "Etc/UTC"
            ),
            initialNow: startTime,
            initialRunning: []
        )
        defer { harness.cleanup() }

        let deferred = await harness.worker.runCycle()
        #expect(deferred == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.executor.executionCount == 0)

        let reported = await harness.statusServer.statuses()
        try #require(reported.map(\.state) == [.evaluating, .deferredQuietHours])
        #expect(reported[1].nextEvaluationAt == nil)
        #expect(reported[1].deferralCount == 0)

        // Advance past quiet hours -> converges cleanly.
        harness.clock.set(startTime + 60)
        let converged = await harness.worker.runCycle()
        #expect(converged == .immediateRepoll)
        #expect(await harness.executor.executionCount == 1)
        let finalStates = await harness.statusServer.statuses().map(\.state)
        #expect(finalStates == [.evaluating, .deferredQuietHours, .evaluating, .ready, .started])
    }

    @Test("AC1: notify-then-proceed grace persists across daemon restart without restarting or duplicating grace")
    func notifyThenProceedGracePersistsAcrossRestart() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .notify_then_proceed,
            deadlineAt: startTime + 86_400,
            initialNow: startTime,
            initialRunning: ["com.example.FixtureEditor"]
        )
        defer { harness.cleanup() }

        let first = await harness.worker.runCycle()
        #expect(first == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.executor.executionCount == 0)

        let afterFirst = await harness.statusServer.statuses()
        try #require(afterFirst.map(\.state) == [.evaluating, .notificationGrace])
        #expect(afterFirst[1].notificationGraceStartedAt == startTime)
        #expect(afterFirst[1].nextEvaluationAt == startTime + 900)

        // Simulate daemon restart by building a fresh coordinator against the same on-disk store.
        let reloaded = UpgradeSafetyDeferralCoordinator(
            retrySeconds: 60,
            detector: harness.detector,
            store: harness.store,
            reporter: harness.statusServer,
            now: { harness.clock.current() }
        )
        harness.clock.set(startTime + 30)
        let midGrace = await reloaded.evaluateBeforePreflight(
            operation: harness.remoteOperation,
            policy: harness.policy
        )
        #expect(midGrace == .deferred(retryAfterSeconds: 60, offerInvalidated: false))
        // Must not emit an invalid duplicate notification-grace event at observedAt > graceStart.
        #expect(await harness.statusServer.statuses().count == 2)

        // Grace outlives the protocol's 120-second lease. A replacement offer
        // must honour the original grace period even with the blocker running.
        harness.clock.set(startTime + 120)
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 5))
        let replacement = try harness.makeOffer(
            operationID: "40000000-0000-4000-8000-000000000091",
            deliveryAttemptID: "50000000-0000-4000-8000-000000000091",
            offeredAt: startTime + 840,
            leaseExpiresAt: startTime + 960
        )
        await harness.operationServer.enqueueOffer(replacement)
        harness.clock.set(startTime + 840)
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.executor.executionCount == 0)
        harness.clock.set(startTime + 900)
        #expect(await harness.worker.runCycle() == .immediateRepoll)
        #expect(await harness.executor.executionCount == 1)
        let statuses = await harness.statusServer.statuses()
        try #require(statuses.map(\.state) == [
            .evaluating, .notificationGrace, .supersededOperationInvalidated,
            .evaluating, .ready, .started,
        ])
        #expect(statuses.last?.notificationGraceStartedAt == startTime)
        #expect(statuses.last?.observedBlockingProcesses == [
            UpgradeSafetyObservedBlockingProcessV1(value: "com.example.FixtureEditor"),
        ])
    }

    @Test("changed quiet hours invalidate expired notice grace even for the same upgrade requirement")
    func semanticPolicyChangeRequiresFreshNotificationGrace() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .notify_then_proceed,
            deadlineAt: startTime + 86_400,
            quietHours: .init(startMinute: 60, endMinute: 120, timeZone: "Etc/UTC"),
            initialNow: startTime,
            initialRunning: ["com.example.FixtureEditor"]
        )
        defer { harness.cleanup() }

        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        let original = await harness.statusServer.statuses()
        try #require(original.map(\.state) == [.evaluating, .notificationGrace])
        #expect(original.last?.notificationGraceStartedAt == startTime)

        // Change only quiet hours in the upgrade-safety policy. Both offers observe a time
        // outside either interval, with the same blocker, requirement ID and deadline.
        var changedSafety = try #require(harness.policy.upgradeSafety)
        changedSafety.quietHours = .init(startMinute: 120, endMinute: 180, timeZone: "Etc/UTC")
        let changedPolicy = try await makeSignedPolicyContext(effectiveRevision: 14, upgradeSafety: changedSafety)
        harness.clock.set(startTime + 30)
        await harness.upgradeSafety.syncPolicy(changedPolicy)
        #expect(await harness.upgradeSafety.companionProjections().isEmpty)

        let replacementTime = startTime + 960 // The original 15-minute grace has elapsed.
        let offer = try harness.makeOffer(
            operationID: "40000000-0000-4000-8000-000000000094",
            deliveryAttemptID: "50000000-0000-4000-8000-000000000094",
            offeredAt: replacementTime,
            leaseExpiresAt: replacementTime + 120,
            policy: changedPolicy
        )
        harness.clock.set(replacementTime)
        let decision = await harness.upgradeSafety.evaluateBeforePreflight(
            operation: try UpgradeSafetyHarness.operation(from: offer),
            policy: changedPolicy
        )
        #expect(decision == .deferred(retryAfterSeconds: 60, offerInvalidated: false))

        let statuses = await harness.statusServer.statuses()
        try #require(statuses.map(\.state) == [
            .evaluating, .notificationGrace, .supersededPolicyChanged, .evaluating, .notificationGrace,
        ])
        #expect(statuses[2].deferralId == original[0].deferralId)
        #expect(statuses[2].notificationGraceStartedAt == startTime)
        #expect(statuses[3].deferralId != original[0].deferralId)
        #expect(statuses[3].notificationGraceStartedAt == nil)
        #expect(statuses[4].notificationGraceStartedAt == replacementTime)
        #expect(statuses[4].nextEvaluationAt == replacementTime + 900)
    }

    @Test("AC3: post-deadline upgrade applies at next opportunity and records deadline-forced disposition")
    func postDeadlineAppliesAndRecordsForcedDisposition() async throws {
        let startTime: UInt64 = 1_800_000_000
        let deadline = startTime + 90
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: deadline,
            initialNow: startTime,
            initialRunning: ["com.example.FixtureEditor"]
        )
        defer { harness.cleanup() }

        // Before deadline: defers.
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.executor.executionCount == 0)

        // Past deadline while blocker is STILL running -> forces upgrade and records forced disposition.
        harness.clock.set(deadline)
        let forced = await harness.worker.runCycle()
        #expect(forced == .immediateRepoll)
        #expect(await harness.executor.executionCount == 1)
        #expect(await harness.operationServer.startCount == 1)

        let statuses = await harness.statusServer.statuses()
        try #require(statuses.map(\.state) == [
            .evaluating, .deferredBlockingProcess, .evaluating, .deadlineForced, .started,
        ])
        #expect(statuses[3].deadlineDisposition == .forced)
        #expect(statuses[4].deadlineDisposition == .forced)
        #expect(statuses[4].operationStartReceiptAcceptedAt == deadline)
        #expect(statuses[4].observedBlockingProcesses == [
            UpgradeSafetyObservedBlockingProcessV1(value: "com.example.FixtureEditor"),
        ])

        // Companion sees post-deadline start confirmation until policy drops the requirement.
        let projections = await harness.upgradeSafety.companionProjections()
        try #require(projections.count == 1)
        #expect(projections[0].state == .deadlineStarted)
        #expect(projections[0].deadlineDisposition == .forced)
    }

    @Test("AC3/AC4: detector failure stays fail-closed even after deadline until a complete pass succeeds")
    func detectorFailureRemainsFailClosedPastDeadline() async throws {
        let startTime: UInt64 = 1_800_000_000
        let deadline = startTime + 45
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: deadline,
            initialNow: startTime,
            initialRunning: [],
            detectorFails: true
        )
        defer { harness.cleanup() }

        // Before deadline with failing detector -> detection-unavailable.
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 45))
        #expect(await harness.executor.executionCount == 0)

        // Past deadline with detector still failing -> deadline-blocked-detection-unavailable, never runs!
        harness.clock.set(deadline)
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.executor.executionCount == 0)
        #expect(await harness.operationServer.startCount == 0)

        let blockedStatuses = await harness.statusServer.statuses()
        try #require(blockedStatuses.map(\.state) == [
            .evaluating, .detectionUnavailable, .evaluating, .deadlineBlockedDetectionUnavailable,
        ])
        #expect(blockedStatuses[3].deadlineDisposition == .blockedDetectionUnavailable)
        #expect(blockedStatuses[3].observedBlockingProcesses == nil)

        // Detector recovers past deadline -> evaluates -> deadline-forced -> started -> converges.
        harness.detector.setFailing(false)
        harness.detector.setRunning(["com.example.FixtureEditor"])
        harness.clock.set(deadline + 60)
        #expect(await harness.worker.runCycle() == .immediateRepoll)
        #expect(await harness.executor.executionCount == 1)

        let finalStates = await harness.statusServer.statuses().map(\.state)
        #expect(finalStates == [
            .evaluating,
            .detectionUnavailable,
            .evaluating,
            .deadlineBlockedDetectionUnavailable,
            .evaluating,
            .deadlineForced,
            .started,
        ])
    }

    @Test("upgrade detection checks both Unicode spellings when they name different apps")
    func blockingAppPathSpellings() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let first = directory.path + "/K.app/Contents"
        let second = directory.path + "/\u{212A}.app/Contents"
        func createApp(_ contents: String, identifier: String) throws {
            try files.createDirectory(atPath: contents, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0
            )
            try plist.write(to: URL(fileURLWithPath: contents + "/Info.plist"))
        }
        try createApp(first, identifier: "example.invalid.first")
        var info = stat()
        let same = lstat(second, &info) == 0
        if !same { try createApp(second, identifier: "example.invalid.second") }
        let detector = DarwinUpgradeSafetyBlockingProcessDetector(executablePaths: {
            [first + "/MacOS/Tool", second + "/MacOS/Tool"]
        })
        let identifiers = ["example.invalid.first", "example.invalid.second"]
        #expect(try detector.runningBundleIdentifiers(identifiers) == (same ? [identifiers[0]] : identifiers))
    }

    @Test("upgrade detection keeps both bundle spellings in the process sample")
    func processSampleBundleKeys() throws {
        let bundles = ["/K.app", "/\u{212A}.app", "/\u{301}Tools/Editor.app"]
        let paths = (bundles + bundles).map { $0 + "/Contents/MacOS/tool" }
        let candidates = try DarwinUpgradeSafetyBlockingProcessDetector.bundlePaths(in: paths)
        #expect(candidates.map { Data($0.utf8) } == bundles.map { Data($0.utf8) })
    }

    @Test("losing the running app's bundle metadata blocks a deadline start until observation recovers")
    func unreadableRunningBundleBlocksDeadlineStart() async throws {
        let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-blocking-app-\(UUID().uuidString)")
        let contents = directory.appending(path: "Fixture Editor.app/Contents")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let metadata = contents.appending(path: "Info.plist")
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.FixtureEditor"], format: .xml, options: 0
        )
        try plist.write(to: metadata)
        let executable = contents.appending(path: "MacOS/Fixture Editor").path
        let detector = DarwinUpgradeSafetyBlockingProcessDetector(executablePaths: { [executable] })
        let start: UInt64 = 1_800_000_000
        let deadline = start + 45
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer, deadlineAt: deadline, initialNow: start, initialRunning: [],
            blockingProcessDetector: detector
        )
        defer { harness.cleanup() }

        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 45))
        #expect(await harness.statusServer.statuses().last?.state == .deferredBlockingProcess)
        try FileManager.default.removeItem(at: metadata)
        harness.clock.set(deadline)

        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.operationServer.startCount == 0)
        #expect(await harness.executor.executionCount == 0)
        let blocked = await harness.statusServer.statuses().last
        #expect(blocked?.deadlineDisposition == .blockedDetectionUnavailable)
        #expect(blocked?.observedBlockingProcesses == nil)
        #expect(await harness.upgradeSafety.companionProjections().map(\.state) == [.deadlineBlockedDetectionUnavailable])

        try plist.write(to: metadata)
        harness.clock.set(deadline + 60)
        #expect(await harness.worker.runCycle() == .immediateRepoll)
        #expect(await harness.operationServer.startCount == 1)
        #expect(await harness.executor.executionCount == 1)
        #expect(await harness.statusServer.statuses().last?.deadlineDisposition == .forced)
        #expect(await harness.upgradeSafety.companionProjections().map(\.state) == [.deadlineStarted])
    }

    @Test("AC1: final live recheck immediately before acceptStart catches a newly launched blocker")
    func finalLiveRecheckCatchesBlockerStartedDuringPreflight() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: startTime + 86_400,
            initialNow: startTime,
            initialRunning: []
        )
        defer { harness.cleanup() }

        // Blocker launches right as dependency prediction runs, AFTER preflight check returned ready!
        harness.predictor.onPredict = { [detector = harness.detector] in
            detector.setRunning(["com.example.FixtureEditor"])
        }

        let outcome = await harness.worker.runCycle()
        #expect(outcome == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.operationServer.startCount == 0)
        #expect(await harness.executor.executionCount == 0)

        let states = await harness.statusServer.statuses().map(\.state)
        #expect(states == [.evaluating, .ready, .evaluating, .deferredBlockingProcess])
    }

    @Test("AC1: expired deferred offer closes chain, clears unstarted journal, and preserves deferral count on replacement")
    func expiredDeferredOfferClosesChainAndCarriesDeferralCount() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: startTime + 86_400,
            initialNow: startTime,
            initialRunning: ["com.example.FixtureEditor"],
            leaseDuration: 120
        )
        defer { harness.cleanup() }

        // Cycle 1: offer 1 defers (deferralCount = 1).
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        #expect(try harness.journal.read() != nil)

        // Offer 1's 120s lease expires while still unstarted -> closes chain and clears journal.
        harness.clock.set(startTime + 120)
        let expiredCycle = await harness.worker.runCycle()
        #expect(expiredCycle == .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds))
        #expect(try harness.journal.read() == nil)

        let afterExpiry = await harness.statusServer.statuses()
        try #require(afterExpiry.map(\.state) == [
            .evaluating, .deferredBlockingProcess, .supersededOperationInvalidated,
        ])
        let firstDeferralID = afterExpiry[0].deferralId

        // Enqueue replacement offer 2 -> new deferralId at seq 0 carrying cumulative deferralCount = 1 -> 2.
        let replacementOffer = try harness.makeOffer(
            operationID: "40000000-0000-4000-8000-000000000099",
            deliveryAttemptID: "50000000-0000-4000-8000-000000000099",
            offeredAt: startTime + 135,
            leaseExpiresAt: startTime + 255
        )
        await harness.operationServer.enqueueOffer(replacementOffer)
        harness.clock.set(startTime + 135)

        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        let allStatuses = await harness.statusServer.statuses()
        try #require(allStatuses.count == 5)
        #expect(allStatuses[3].deferralId != firstDeferralID)
        #expect(allStatuses[3].sequence == 0)
        #expect(allStatuses[3].state == .evaluating)
        #expect(allStatuses[3].deferralCount == 1)
        #expect(allStatuses[4].state == .deferredBlockingProcess)
        #expect(allStatuses[4].deferralCount == 2)
    }

    @Test("an expired upgrade recovers its lost start receipt before polling another offer")
    func expiredUpgradeRecoversPersistedStart() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: startTime + 86_400,
            initialNow: startTime,
            initialRunning: [],
            leaseDuration: 120
        )
        defer { harness.cleanup() }

        // The server accepts the start, but the daemon never sees the receipt.
        await harness.operationServer.setStartResponseLost(true)
        let retry = HomebrewRemoteOperationWorkerCycleOutcome.recoveryRetry(
            afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds
        )
        #expect(await harness.worker.runCycle() == retry)
        let pending = try #require(try harness.journal.read())
        let startRequest = try #require(pending.startRequest)
        #expect(pending.startReceipt == nil)
        #expect(try decodeOperationJournalRecordV1(pending.record).phase == "preflight-accepted")
        #expect(await harness.executor.executionCount == 0)
        let firstAttemptCount = await harness.operationServer.startCount

        harness.clock.set(startTime + 120)
        harness.detector.setRunning(["com.example.FixtureEditor"])
        #expect(await harness.worker.runCycle() == retry)
        #expect(try harness.journal.read()?.record == pending.record)
        #expect(try harness.journal.read()?.startRequest == startRequest)
        #expect(await harness.operationServer.startCount > firstAttemptCount)
        #expect(await harness.statusServer.statuses().map(\.state) == [.evaluating, .ready])

        await harness.operationServer.setStartResponseLost(false)
        #expect(await harness.worker.runCycle() == .immediateRepoll)
        let terminal = try #require(try harness.journal.read())
        #expect(terminal.startRequest == startRequest)
        let receipt = try decodeOperationStartReceiptV1(try #require(terminal.startReceipt))
        #expect(receipt.acceptedAt == startTime)
        #expect(terminal.acknowledgementReceipt == pending.acknowledgementReceipt)
        #expect(terminal.recoveryContext == pending.recoveryContext)
        let report = try decodeHomebrewContainmentReportV1(try #require(terminal.report))
        #expect(report.executionId == receipt.operationId)
        #expect(report.outcome == .containmentUnknown)
        let resultReceipt = try decodeOperationResultReceiptV1(try #require(terminal.resultReceipt))
        #expect(resultReceipt.operationId == receipt.operationId)
        #expect(resultReceipt.targetState == "failed")
        #expect(await harness.executor.executionCount == 0)
        let attempts = await harness.operationServer.startAttempts
        #expect(attempts.last == startRequest)
        #expect(attempts.allSatisfy { $0 == startRequest })

        let replacement = try harness.makeOffer(
            operationID: "40000000-0000-4000-8000-000000000099",
            deliveryAttemptID: "50000000-0000-4000-8000-000000000099",
            offeredAt: startTime + 120,
            leaseExpiresAt: startTime + 240
        )
        await harness.operationServer.enqueueOffer(replacement)
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        let statuses = await harness.statusServer.statuses()
        #expect(statuses.last?.operationId == replacement.operationId)
        #expect(statuses.last?.state == .deferredBlockingProcess)
        #expect(await harness.executor.executionCount == 0)
    }

    @Test("AC1: policy requirement removal closes active deferral chain and prunes companion state")
    func policyRequirementRemovalClosesChainAndPrunesCompanion() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: startTime + 86_400,
            initialNow: startTime,
            initialRunning: ["com.example.FixtureEditor"]
        )
        defer { harness.cleanup() }

        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.upgradeSafety.companionProjections().count == 1)

        let policyWithoutSafety = try await makeSignedPolicyContext(
            effectiveRevision: 14,
            upgradeSafety: nil
        )
        harness.clock.set(startTime + 20)
        await harness.upgradeSafety.syncPolicy(policyWithoutSafety)

        let statuses = await harness.statusServer.statuses()
        try #require(statuses.map(\.state) == [
            .evaluating, .deferredBlockingProcess, .cancelledRequirementRemoved,
        ])
        #expect(await harness.upgradeSafety.companionProjections().isEmpty)
    }

    @Test("AC1: transient status reporting outage fails closed and replays exact status bytes on recovery")
    func statusOutageFailsClosedAndReplaysExactBytes() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: startTime + 86_400,
            initialNow: startTime,
            initialRunning: []
        )
        defer { harness.cleanup() }

        await harness.statusServer.setUnavailable(true)
        #expect(await harness.worker.runCycle() == .recoveryRetry(afterSeconds: 60))
        #expect(await harness.executor.executionCount == 0)
        #expect(await harness.operationServer.startCount == 0)
        #expect(await harness.statusServer.statuses().isEmpty)

        // Restore reporting -> drains persisted evaluating event, evaluates ready, and converges.
        await harness.statusServer.setUnavailable(false)
        harness.clock.set(startTime + 15)
        #expect(await harness.worker.runCycle() == .immediateRepoll)
        #expect(await harness.executor.executionCount == 1)
        #expect(await harness.statusServer.statuses().map(\.state) == [.evaluating, .ready, .started])
        let attempts = await harness.statusServer.attempts
        try #require(attempts.count == 4)
        #expect(attempts[0] == attempts[1])
    }

    @Test("a status the server keeps refusing is dropped, but not at once")
    func lastingStatusRefusalIsDropped() async throws {
        let startTime: UInt64 = 1_800_000_000
        let harness = try await UpgradeSafetyHarness(
            blockingBehavior: .defer,
            deadlineAt: startTime + 86_400,
            initialNow: startTime,
            initialRunning: []
        )
        defer { harness.cleanup() }

        await harness.statusServer.setRefusing(true)
        _ = await harness.worker.runCycle()
        let sent = await harness.statusServer.attempts
        let refused = try #require(sent.first)

        // Refused often enough, but not for long enough.
        harness.clock.set(startTime + 299)
        for _ in 0 ..< 5 {
            #expect(await harness.upgradeSafety.drainPendingDeliveries() == false)
        }

        // The first offer's lease has ended, so the server offers the upgrade again.
        let renewed = try harness.makeOffer(
            operationID: "40000000-0000-4000-8000-000000000096",
            deliveryAttemptID: "50000000-0000-4000-8000-000000000096",
            offeredAt: startTime + 300,
            leaseExpiresAt: startTime + 420
        )
        await harness.operationServer.enqueueOffer(renewed)
        harness.clock.set(startTime + 300)

        // The status is dropped while the renewed offer is valid. That is no permission to upgrade.
        let decision = await harness.upgradeSafety.evaluateBeforePreflight(
            operation: try UpgradeSafetyHarness.operation(from: renewed),
            policy: harness.policy
        )
        #expect(decision == .deferred(retryAfterSeconds: 60, offerInvalidated: false))
        let pending = try #require(try harness.store.load()).pendingDeliveries
        #expect(!pending.contains { $0.wireBytes == refused })
        _ = await harness.worker.runCycle()
        #expect(await harness.executor.executionCount == 0)
        #expect(await harness.statusServer.statuses().isEmpty)

        // Once the server accepts statuses again, the renewed offer is evaluated and runs.
        await harness.statusServer.setRefusing(false)
        for _ in 0 ..< 2 {
            _ = await harness.worker.runCycle()
        }
        #expect(await harness.executor.executionCount == 1)
        let statuses = await harness.statusServer.statuses()
        #expect(statuses.map(\.state) == [.evaluating, .ready, .started])
        #expect(statuses.allSatisfy { $0.operationId == renewed.operationId })
    }

    @Test("the detector sees an application from a different user's session")
    func productionDetectorFindsUserSessionApplication() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = directory.appendingPathComponent("Fixture Editor.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let identifier = "com.example.FixtureEditor"
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0
        )
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        // The kernel fixture describes an app outside the daemon's login session. AppKit in the
        // daemon would see none of these applications. The real bundle reader resolves the ID.
        let path = contents.appendingPathComponent("MacOS/Fixture Editor").path
        let detector = DarwinUpgradeSafetyBlockingProcessDetector(executablePaths: { ["/sbin/launchd", path] })
        #expect(try detector.runningBundleIdentifiers(["com.example.Absent", identifier]) == [identifier])
        #expect(try detector.runningBundleIdentifiers(["com.example.Absent"]) == [])
        #expect(throws: UpgradeSafetyDeferralError.invalidPolicy) {
            _ = try detector.runningBundleIdentifiers([identifier, identifier])
        }

        // A running executable whose bundle metadata is no longer readable is not a clear result.
        try FileManager.default.removeItem(at: contents.appendingPathComponent("Info.plist"))
        #expect(throws: UpgradeSafetyDeferralError.detectionUnavailable) {
            _ = try detector.runningBundleIdentifiers([identifier])
        }
    }

    @Test("an unavailable process snapshot cannot clear blockers")
    func productionDetectorRefusesUnavailableSnapshot() {
        let detector = DarwinUpgradeSafetyBlockingProcessDetector(executablePaths: { nil })
        #expect(throws: UpgradeSafetyDeferralError.detectionUnavailable) {
            _ = try detector.runningBundleIdentifiers(["com.example.FixtureEditor"])
        }
    }
}

// MARK: - Synthetic Test Harness

private final class UpgradeSafetyHarness: Sendable {
    static let target = HomebrewPackageReferenceV1(
        kind: .cask,
        identity: "homebrew/cask/fixture-editor"
    )
    static let instanceID = "20000000-0000-4000-8000-000000000002"
    static let deviceID = "30000000-0000-4000-8000-000000000003"
    static let deviceKeyID = "40000000-0000-4000-8000-000000000004"

    let directory: URL
    let clock: TestClock
    let detector: MutableDetector
    let store: DarwinUpgradeSafetyDeferralStore
    let statusServer: SyntheticUpgradeSafetyStatusServer
    let operationServer: UpgradeSafetyOperationServerFixture
    let journal: DarwinHomebrewRemoteOperationJournal
    let policy: PolicyEnforcementContext
    let remoteOperation: HomebrewContainmentRemoteOperation
    let predictor: HookablePlanPredictor
    let executor: RecordingUpgradeExecutor
    let upgradeSafety: UpgradeSafetyDeferralCoordinator
    let worker: HomebrewRemoteOperationWorker

    init(
        blockingBehavior: EffectivePolicyEnvelopeV2UpgradeSafetyPackageBlockingBehavior,
        deadlineAt: UInt64?,
        quietHours: EffectivePolicyEnvelopeV2UpgradeSafetyQuietHours = .init(
            startMinute: 60,
            endMinute: 120,
            timeZone: "Etc/UTC"
        ),
        initialNow: UInt64,
        initialRunning: [String],
        detectorFails: Bool = false,
        leaseDuration: UInt64 = 120,
        blockingProcessDetector: (any UpgradeSafetyBlockingProcessDetecting)? = nil
    ) async throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-upgrade-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        clock = TestClock(now: initialNow)
        detector = MutableDetector(running: initialRunning, failing: detectorFails)
        store = DarwinUpgradeSafetyDeferralStore(directory: directory.path)
        statusServer = SyntheticUpgradeSafetyStatusServer(now: { [clock] in clock.current() })

        let upgradeSafetyPolicy = EffectivePolicyEnvelopeV2UpgradeSafety(
            quietHours: quietHours,
            packages: [
                EffectivePolicyEnvelopeV2UpgradeSafetyPackage(
                    package: .init(kind: .cask, identity: Self.target.identity),
                    targetVersion: "2.1.0",
                    upgradeRequirementId: "60000000-0000-4000-8000-000000000006",
                    deadlineAt: deadlineAt,
                    blockingBehavior: blockingBehavior,
                    blockingProcesses: [.init(value: "com.example.FixtureEditor")]
                ),
            ]
        )
        policy = try await makeSignedPolicyContext(
            effectiveRevision: 13,
            upgradeSafety: upgradeSafetyPolicy
        )

        let initialOffer = try Self.makeOffer(
            operationID: "40000000-0000-4000-8000-000000000010",
            deliveryAttemptID: "50000000-0000-4000-8000-000000000010",
            policy: policy,
            offeredAt: initialNow,
            leaseExpiresAt: initialNow + leaseDuration
        )
        remoteOperation = try Self.operation(from: initialOffer)

        operationServer = UpgradeSafetyOperationServerFixture(
            initialOffers: [initialOffer],
            now: { [clock] in clock.current() }
        )
        let client = HomebrewRemoteOperationClient(
            ports: operationServer.ports(),
            now: { [clock] in clock.current() },
            wait: { _ in }
        )
        journal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path)
        let committer = HomebrewRemoteOperationJournalCommitter(
            journal: journal,
            client: client,
            now: { [clock] in clock.current() }
        )
        let upgraded = UpgradeState()
        executor = RecordingUpgradeExecutor(onExecute: {
            upgraded.applied.withLock { $0 = true }
        })
        let stateCollector = ClosureStateCollector(collectState: {
            let isUpgraded = upgraded.applied.withLock { $0 }
            let entry = HomebrewAuthoritativePackageState.Entry(
                reference: Self.target,
                contentDigest: Data(repeating: isUpgraded ? 0x22 : 0x11, count: 32),
                isOutdated: !isUpgraded,
                isOutdatedGreedy: false
            )
            return try HomebrewAuthoritativePackageState(entries: [entry])
        })
        predictor = HookablePlanPredictor()
        upgradeSafety = UpgradeSafetyDeferralCoordinator(
            retrySeconds: 60,
            detector: blockingProcessDetector ?? detector,
            store: store,
            reporter: statusServer,
            now: { [clock] in clock.current() }
        )
        let policyProvider = StaticPolicyProvider(context: policy)
        let reportLatch = VolatileHomebrewContainmentReportLatch()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: policyProvider,
            predictor: predictor,
            stateCollector: stateCollector,
            executor: executor,
            reportSink: HomebrewContainmentReportSink { [operationServer] report in
                await operationServer.recordReport(report)
            },
            reportLatch: reportLatch,
            mirrorAdmission: NoHomebrewMirrorAdmission(),
            upgradeSafetyGate: upgradeSafety
        )
        let adapter = HomebrewContainmentRemoteOperationAdapter(
            invocationGate: NoopInvocationGate(),
            reportLatch: reportLatch,
            targetBindingProvider: StaticTargetBindingProvider(binding: remoteOperation.targetBinding),
            policyRefresher: NoopPolicyRefresher(),
            policyIdentityProvider: policyProvider,
            runner: coordinator,
            committer: committer,
            upgradeSafetyGate: upgradeSafety,
            upgradeSafetyPolicyProvider: policyProvider
        )
        worker = HomebrewRemoteOperationWorker(
            client: client,
            committer: committer,
            adapter: adapter,
            upgradeSafetyDrainer: upgradeSafety
        )
    }

    func makeOffer(
        operationID: String,
        deliveryAttemptID: String,
        offeredAt: UInt64,
        leaseExpiresAt: UInt64,
        policy updatedPolicy: PolicyEnforcementContext? = nil
    ) throws -> OperationOfferV1 {
        try Self.makeOffer(
            operationID: operationID,
            deliveryAttemptID: deliveryAttemptID,
            policy: updatedPolicy ?? policy,
            offeredAt: offeredAt,
            leaseExpiresAt: leaseExpiresAt
        )
    }

    static func operation(from offer: OperationOfferV1) throws -> HomebrewContainmentRemoteOperation {
        HomebrewContainmentRemoteOperation(
            operationID: try #require(UUID(uuidString: offer.operationId)),
            deliveryAttemptID: try #require(UUID(uuidString: offer.deliveryAttemptId)),
            canonicalOfferDigest: try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                offer.offerDigest,
                expectedByteCount: 32
            ),
            operation: .upgrade,
            target: offer.target,
            caskUpgradePolicy: offer.caskUpgradePolicy,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: offer.targetBinding.endpointId,
                deviceKeyID: offer.targetBinding.deviceKeyId,
                deviceKeyFingerprint: offer.targetBinding.deviceKeyFingerprint,
                authorityVersion: offer.targetBinding.authorityVersion
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(
                effectiveRevision: offer.policyIdentity.effectiveRevision,
                authenticatedEnvelopeDigest: offer.policyIdentity.authenticatedEnvelopeDigest
            ),
            leaseExpiresAt: offer.leaseExpiresAt
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func makeOffer(
        operationID: String,
        deliveryAttemptID: String,
        policy: PolicyEnforcementContext,
        offeredAt: UInt64,
        leaseExpiresAt: UInt64
    ) throws -> OperationOfferV1 {
        try buildOperationOfferV1(OperationOfferDraftV1(
            operationId: operationID,
            deliveryAttemptId: deliveryAttemptID,
            requestDigest: digestText(0x10),
            targetBinding: TargetBindingV1(
                endpointId: deviceID,
                deviceKeyId: deviceKeyID,
                deviceKeyFingerprint: digestText(0x20),
                authorityVersion: 1
            ),
            operation: .upgrade,
            target: target,
            caskUpgradePolicy: .skipSelfUpdating,
            policyIdentity: PolicyIdentityV1(
                effectiveRevision: policy.effectiveRevision,
                authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest
            ),
            offeredAt: offeredAt,
            leaseExpiresAt: leaseExpiresAt
        ))
    }

    private static func digestText(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: byte, count: Int(CommandLimitsV1.digestBytes))
        )
    }
}

private func makeSignedPolicyContext(
    effectiveRevision: UInt64,
    upgradeSafety: EffectivePolicyEnvelopeV2UpgradeSafety?
) async throws -> PolicyEnforcementContext {
    let payload = EffectivePolicyPayloadV2(
        formulae: .init(admission: .open, allowed: [], required: [], prohibited: []),
        casks: .init(admission: .open, allowed: [], required: [], prohibited: []),
        upgradeSafety: upgradeSafety
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    let key = P256.Signing.PrivateKey()
    let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
        key.publicKey.x963Representation
    )
    let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
    let pinnedTrust = PolicyPinnedTrustV2(
        instanceId: UpgradeSafetyHarness.instanceID,
        deviceId: UpgradeSafetyHarness.deviceID,
        policyKeyEpoch: 7,
        policyRootPublicKey: publicKey,
        policyRootFingerprint: fingerprint
    )
    var envelope = EffectivePolicyEnvelopeV2(
        instanceId: pinnedTrust.instanceId,
        deviceId: pinnedTrust.deviceId,
        baselineRevision: 11,
        effectiveRevision: effectiveRevision,
        signingKeyEpoch: pinnedTrust.policyKeyEpoch,
        issuedAt: 1_800_000_000,
        payload: payload,
        canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: payloadBytes))
        ),
        canonicalPayloadLength: UInt64(payloadBytes.count),
        signatures: [.init(
            epoch: pinnedTrust.policyKeyEpoch,
            signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                    try key.signature(for: Data()).rawRepresentation
                )
            )
        )]
    )
    envelope.signatures[0].signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            try key.signature(
                for: EffectivePolicyProtocolV2.buildSignedBytes(envelope)
            ).rawRepresentation
        )
    )
    let verifiedState = try VerifiedPolicyStateCodec.makeLastKnownGood(
        pinnedTrust: pinnedTrust,
        envelope: envelope
    )
    return try await PolicyTrustManager(
        store: InMemoryPolicyTrustStore(initialState: verifiedState)
    ).enforcementContext(authority: PolicyBootstrapAuthority(
        instanceId: pinnedTrust.instanceId,
        deviceId: pinnedTrust.deviceId,
        activeDeviceKeyFingerprint: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x44, count: EffectivePolicyV2Generated.payloadDigestBytes)
        ),
        deviceAuthorityVersion: 1,
        canonicalOrigin: "https://control.brewmdm.example",
        expectedPolicyKeyEpoch: pinnedTrust.policyKeyEpoch
    ))
}

private final class UpgradeState: Sendable {
    let applied = Mutex(false)
}

private final class TestClock: Sendable {
    private let value: Mutex<UInt64>
    init(now: UInt64) { value = Mutex(now) }
    func current() -> UInt64 { value.withLock { $0 } }
    func set(_ next: UInt64) { value.withLock { $0 = next } }
}

private final class MutableDetector: UpgradeSafetyBlockingProcessDetecting, Sendable {
    private struct State: Sendable {
        var running: [String]
        var failing: Bool
    }
    private let state: Mutex<State>

    init(running: [String], failing: Bool = false) {
        state = Mutex(State(running: running.sorted(), failing: failing))
    }

    func setRunning(_ values: [String]) {
        state.withLock { $0.running = values.sorted() }
    }

    func setFailing(_ value: Bool) {
        state.withLock { $0.failing = value }
    }

    func runningBundleIdentifiers(_: [String]) throws -> [String] {
        let snapshot = state.withLock { $0 }
        if snapshot.failing { throw UpgradeSafetyDeferralError.detectionUnavailable }
        return snapshot.running
    }
}

private final class HookablePlanPredictor: HomebrewDependencyPlanPredicting, Sendable {
    private let hook = Mutex<(@Sendable () -> Void)?>(nil)

    var onPredict: (@Sendable () -> Void)? {
        get { hook.withLock { $0 } }
        set { hook.withLock { $0 = newValue } }
    }

    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2 {
        hook.withLock { $0 }?()
        return HomebrewDependencyPlanV2(operation: operation, target: target, references: [target])
    }
}

private actor RecordingUpgradeExecutor: HomebrewFixedOperationExecuting {
    private let onExecute: @Sendable () -> Void
    private(set) var executionCount = 0

    init(onExecute: @escaping @Sendable () -> Void) {
        self.onExecute = onExecute
    }

    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) async throws {
        executionCount += 1
        onExecute()
    }

    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?
    ) async throws {
        executionCount += 1
        onExecute()
    }
}

private struct ClosureStateCollector: HomebrewAuthoritativeStateCollecting {
    let collectState: @Sendable () throws -> HomebrewAuthoritativePackageState
    func collect() async throws -> HomebrewAuthoritativePackageState { try collectState() }
}

private struct StaticPolicyProvider:
    HomebrewPolicyEnforcementContextProviding,
    HomebrewContainmentRemotePolicyIdentityProviding
{
    let context: PolicyEnforcementContext

    func enforcementContext() async throws -> PolicyEnforcementContext { context }

    func currentPolicyIdentity() async throws -> HomebrewContainmentRemotePolicyIdentity {
        HomebrewContainmentRemotePolicyIdentity(
            effectiveRevision: context.effectiveRevision,
            authenticatedEnvelopeDigest: context.authenticatedEnvelopeDigest
        )
    }
}

private struct StaticTargetBindingProvider: HomebrewContainmentRemoteTargetBindingProviding {
    let binding: HomebrewContainmentRemoteTargetBinding
    func currentTargetBinding() async throws -> HomebrewContainmentRemoteTargetBinding { binding }
}

private struct NoopPolicyRefresher: HomebrewContainmentRemotePolicyRefreshing {
    func refresh() async throws {}
}

private final class NoopInvocationLease: HomebrewContainmentInvocationLease {
    func release() {}
}

private struct NoopInvocationGate: HomebrewContainmentInvocationGating {
    func acquire() throws -> any HomebrewContainmentInvocationLease { NoopInvocationLease() }
}
