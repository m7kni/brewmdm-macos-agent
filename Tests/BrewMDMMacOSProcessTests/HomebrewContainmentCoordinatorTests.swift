import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMInventoryCollector
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMMacOSProcess

@Suite("Homebrew containment coordinator")
struct HomebrewContainmentCoordinatorTests {
    @Test("outdated state contributes to the authoritative state digest")
    func outdatedStateContributesToAuthoritativeStateDigest() throws {
        let target = reference(.formula, "homebrew/core/git")
        let current = try authoritativeState([
            stateEntry(target, marker: 0x10, isOutdated: false),
        ])
        let outdated = try authoritativeState([
            stateEntry(target, marker: 0x10, isOutdated: true),
        ])

        #expect(current.digest != outdated.digest)
    }

    @Test("greedy outdated state contributes independently to the authoritative state digest")
    func greedyOutdatedStateContributesToAuthoritativeStateDigest() throws {
        let target = reference(.cask, "homebrew/cask/example")
        let current = try authoritativeState([
            stateEntry(target, marker: 0x10, isOutdated: false, isOutdatedGreedy: false),
        ])
        let greedyOutdated = try authoritativeState([
            stateEntry(target, marker: 0x10, isOutdated: false, isOutdatedGreedy: true),
        ])

        #expect(current.digest != greedyOutdated.digest)
    }

    @Test("v1 authoritative state recovery frames are refused")
    func v1AuthoritativeStateRecoveryFrameIsRefused() throws {
        let target = reference(.cask, "homebrew/cask/example")
        let state = try authoritativeState([
            stateEntry(target, marker: 0x10, isOutdated: false, isOutdatedGreedy: true),
        ])
        let context = try HomebrewContainmentRemoteRecoveryContext(
            plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            ),
            preState: state
        )
        var bytes = try context.canonicalBytes()
        let v2 = Data("brewmdm.homebrew-authoritative-state-recovery/v2".utf8)
        let v1 = Data("brewmdm.homebrew-authoritative-state-recovery/v1".utf8)
        let range = try #require(bytes.range(of: v2))
        bytes.replaceSubrange(range, with: v1)

        #expect(throws: HomebrewContainmentCoordinatorError.invalidState) {
            try HomebrewContainmentRemoteRecoveryContext(canonicalBytes: bytes)
        }
    }

    @Test("tap launch boundary refuses a changed accepted start pre-state")
    func tapLaunchBoundaryRefusesChangedAcceptedStartPreState() async throws {
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open),
            allowedTaps: ["acme/tools"]
        )
        let accepted = try authoritativeState([])
        let changed = try authoritativeState([
            stateEntry(reference(.formula, "homebrew/core/git"), marker: 0x42)
        ])
        let launcher = TapLaunchCounter()
        let latchDirectory = try ContainmentReportLatchDirectoryFixture()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: [accepted, accepted, changed, changed]),
            executor: FixedExecutor(),
            tapExecutor: TapOperationExecutor(launcher: launcher),
            reportSink: ReportSink(), reportLatch: latchDirectory.latch()
        )
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x11, count: 32)
        )
        let offer = try buildTapOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            requestDigest: digest,
            targetBinding: .init(
                endpointId: "30000000-0000-4000-8000-000000000001",
                deviceKeyId: "40000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: digest, authorityVersion: 1
            ),
            tap: .init(name: "acme/tools", gitRemoteURL: "https://github.com/acme/homebrew-tools"),
            policyIdentity: .init(
                effectiveRevision: policy.effectiveRevision,
                authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest
            ), offeredAt: 1, leaseExpiresAt: 100
        ))

        let acceptedDigest = try await coordinator.prepareTapOperation(offer)
        let bytes = try await coordinator.executeTapOperation(
            offer, acceptedStartPreState: acceptedDigest,
            fixedPlanBytes: try buildHomebrewDependencyPlanBytesV3(
                operation: .tapAdd, target: .init(kind: .tap, identity: offer.tap.name), references: []
            ),
            finalTargetBindingProvider: CompositionTapBindingProvider(bindings: [.init(
                endpointID: offer.targetBinding.endpointId,
                deviceKeyID: offer.targetBinding.deviceKeyId,
                deviceKeyFingerprint: offer.targetBinding.deviceKeyFingerprint,
                authorityVersion: offer.targetBinding.authorityVersion
            )])
        )
        let report = try decodeHomebrewContainmentReportV1(bytes)

        #expect(report.outcome == .preStateChanged)
        #expect(report.preStateDigest == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(acceptedDigest))
        #expect(await launcher.count == 0)
        #expect(try latchDirectory.latch().pendingReport() == report)
    }

    @Test("production tap composition refuses policy revocation at the launch boundary")
    func productionTapCompositionRefusesLaunchBoundaryPolicyRevocation() async throws {
        let admitted = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open),
            allowedTaps: ["acme/tools"]
        )
        let revoked = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open),
            allowedTaps: []
        )
        let state = try authoritativeState([])
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x11, count: 32)
        )
        let offer = try buildTapOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000031",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000031",
            requestDigest: digest,
            targetBinding: .init(
                endpointId: "30000000-0000-4000-8000-000000000001",
                deviceKeyId: "40000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: digest, authorityVersion: 1
            ),
            tap: .init(name: "acme/tools", gitRemoteURL: "https://github.com/acme/homebrew-tools"),
            policyIdentity: .init(
                effectiveRevision: admitted.effectiveRevision,
                authenticatedEnvelopeDigest: admitted.authenticatedEnvelopeDigest
            ), offeredAt: 1, leaseExpiresAt: 100
        ))
        let fixture = try ProductionTapCompositionFixture(
            policy: admitted, state: state, offer: offer, crashAt: nil,
            policySequence: Array(repeating: admitted, count: 7) + [revoked]
        )

        #expect(try await fixture.makeWorker().runThrowing(
            offer, exactOfferBytes: JSONEncoder().encode(offer)
        ))

        #expect(await fixture.launcher.count == 0)
        #expect(await fixture.submittedReports().map(\.outcome) == [.policyUnavailableOrCorrupt])
        #expect(fixture.recorder.events.contains {
            $0.boundary == .latchReplace && $0.phase == .did
        })
        #expect(try fixture.latch.pendingReport() == nil)
    }

    @Test("production tap composition refuses target authority change at the launch boundary")
    func productionTapCompositionRefusesLaunchBoundaryTargetAuthorityChange() async throws {
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open),
            allowedTaps: ["acme/tools"]
        )
        let state = try authoritativeState([])
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x11, count: 32)
        )
        let offer = try buildTapOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000032",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000032",
            requestDigest: digest,
            targetBinding: .init(
                endpointId: "30000000-0000-4000-8000-000000000001",
                deviceKeyId: "40000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: digest, authorityVersion: 1
            ),
            tap: .init(name: "acme/tools", gitRemoteURL: "https://github.com/acme/homebrew-tools"),
            policyIdentity: .init(
                effectiveRevision: policy.effectiveRevision,
                authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest
            ), offeredAt: 1, leaseExpiresAt: 100
        ))
        let offeredBinding = HomebrewContainmentRemoteTargetBinding(
            endpointID: offer.targetBinding.endpointId,
            deviceKeyID: offer.targetBinding.deviceKeyId,
            deviceKeyFingerprint: offer.targetBinding.deviceKeyFingerprint,
            authorityVersion: offer.targetBinding.authorityVersion
        )
        let changedBinding = HomebrewContainmentRemoteTargetBinding(
            endpointID: offer.targetBinding.endpointId,
            deviceKeyID: "40000000-0000-4000-8000-000000000099",
            deviceKeyFingerprint: offer.targetBinding.deviceKeyFingerprint,
            authorityVersion: offer.targetBinding.authorityVersion + 1
        )
        let fixture = try ProductionTapCompositionFixture(
            policy: policy, state: state, offer: offer, crashAt: nil,
            bindingSequence: Array(repeating: offeredBinding, count: 3) + [changedBinding]
        )

        #expect(try await fixture.makeWorker().runThrowing(
            offer, exactOfferBytes: JSONEncoder().encode(offer)
        ))

        #expect(await fixture.launcher.count == 0)
        #expect(await fixture.submittedReports().map(\.outcome) == [.targetDenied])
        #expect(fixture.recorder.events.contains {
            $0.boundary == .latchReplace && $0.phase == .did
        })
        #expect(try fixture.latch.pendingReport() == nil)
    }

    @Test("production tap composition recovers every durable boundary without relaunch")
    func productionTapCompositionRecoversEveryDurableBoundary() async throws {
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open),
            allowedTaps: ["acme/tools"]
        )
        let state = try authoritativeState([])
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x11, count: 32)
        )
        let offer = try buildTapOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            requestDigest: digest,
            targetBinding: .init(
                endpointId: "30000000-0000-4000-8000-000000000001",
                deviceKeyId: "40000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: digest, authorityVersion: 1
            ),
            tap: .init(name: "acme/tools", gitRemoteURL: "https://github.com/acme/homebrew-tools"),
            policyIdentity: .init(
                effectiveRevision: policy.effectiveRevision,
                authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest
            ), offeredAt: 1, leaseExpiresAt: 100
        ))
        let offerBytes = try JSONEncoder().encode(offer)

        let baseline = try ProductionTapCompositionFixture(
            policy: policy, state: state, offer: offer, crashAt: nil
        )
        do {
            #expect(try await baseline.makeWorker().runThrowing(offer, exactOfferBytes: offerBytes))
        } catch {
            Issue.record("production tap baseline error: \(error); events: \(baseline.recorder.events)")
            return
        }
        let events = baseline.recorder.events
        for required in [
            TapAttemptBoundary.journalDirectoryFsync, .latchRetain, .latchReplace,
            .mutationLaunch, .containmentDelivery, .latchClear,
        ] {
            #expect(events.contains { $0.boundary == required && $0.phase == .will })
            #expect(events.contains { $0.boundary == required && $0.phase == .did })
        }
        func assertPrecedes(
            _ predecessor: TapAttemptBoundary, _ successor: TapAttemptBoundary
        ) {
            let successorIndex = events.firstIndex {
                $0.boundary == successor && $0.phase == .will
            }
            #expect(successorIndex != nil, "missing \(successor.rawValue).will")
            if let successorIndex {
                #expect(events[..<successorIndex].contains {
                    $0.boundary == predecessor && $0.phase == .did
                }, "\(successor.rawValue) preceded \(predecessor.rawValue) durability")
            }
        }
        for networkBoundary in [
            TapAttemptBoundary.networkAck, .networkStart, .networkResult,
        ] {
            assertPrecedes(.journalDirectoryFsync, networkBoundary)
        }
        assertPrecedes(.journalDirectoryFsync, .mutationLaunch)
        assertPrecedes(.latchRetain, .mutationLaunch)
        assertPrecedes(.journalDirectoryFsync, .containmentDelivery)
        let deliveryStart = events.firstIndex {
            $0.boundary == .containmentDelivery && $0.phase == .will
        }
        let latchClearStart = events.firstIndex {
            $0.boundary == .latchClear && $0.phase == .will
        }
        #expect(deliveryStart != nil && latchClearStart != nil)
        if let deliveryStart, let latchClearStart {
            #expect(deliveryStart < latchClearStart, "latch clearance preceded report delivery")
        }
        #expect(await baseline.launcher.count == 1)
        #expect(try baseline.latch.pendingReport() == nil)

        var seen = Set<String>()
        let crashPoints = events.compactMap { event -> (TapAttemptBoundary, TapAttemptBoundaryPhase)? in
            let key = "\(event.boundary.rawValue).\(event.phase.rawValue)"
            return seen.insert(key).inserted ? (event.boundary, event.phase) : nil
        }
        for crashPoint in crashPoints {
            let fixture = try ProductionTapCompositionFixture(
                policy: policy, state: state, offer: offer, crashAt: crashPoint
            )
            do {
                _ = try await fixture.makeWorker().runThrowing(
                    offer, exactOfferBytes: offerBytes
                )
            } catch {
                // The injected crash is the boundary under test.
            }
            do {
                #expect(try await fixture.makeWorker().drainThrowing(), "\(crashPoint.0.rawValue).\(crashPoint.1.rawValue)")
            } catch {
                Issue.record("\(crashPoint.0.rawValue).\(crashPoint.1.rawValue) recovery error: \(error); events: \(fixture.recorder.events)")
                continue
            }
            #expect(await fixture.launcher.count <= 1, "\(crashPoint.0.rawValue).\(crashPoint.1.rawValue)")
            if let pending = try fixture.latch.pendingReport() {
                let summary = fixture.recorder.events.map {
                    "\($0.boundary.rawValue).\($0.phase.rawValue)"
                }.joined(separator: ",")
                Issue.record("\(crashPoint.0.rawValue).\(crashPoint.1.rawValue) left \(pending.outcome.rawValue); events: \(summary)")
            }
        }
    }

    @Test("remote initial policy failure persists prelaunch evidence")
    func remoteInitialPolicyFailurePersistsPrelaunchEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(failing: true),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: []),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000221",
                target: target,
                policy: policy
            ),
            committer: committer
        )

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(await committer.prelaunchFailures == [.policyUnavailableOrChanged])
    }

    @Test("remote initial policy mismatch persists prelaunch evidence")
    func remoteInitialPolicyMismatchPersistsPrelaunchEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let expected = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let changed = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [changed]),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: []),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000222",
                target: target,
                policy: expected
            ),
            committer: committer
        )

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(await committer.prelaunchFailures == [.policyUnavailableOrChanged])
    }

    @Test("remote initial state failure persists prelaunch evidence")
    func remoteInitialStateFailurePersistsPrelaunchEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: []),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000223",
                target: target,
                policy: policy
            ),
            committer: committer
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(await committer.prelaunchFailures == [.authoritativeStateUnavailable])
    }

    @Test("remote immediate state failure persists prelaunch evidence")
    func remoteImmediateStateFailurePersistsPrelaunchEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [state]),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000224",
                target: target,
                policy: policy
            ),
            committer: committer
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(await committer.prelaunchFailures == [.authoritativeStateUnavailable])
    }

    @Test("remote second policy read failure persists prelaunch evidence")
    func remoteSecondPolicyReadFailurePersistsPrelaunchEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: ExhaustingPolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [state, state]),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000225",
                target: target,
                policy: policy
            ),
            committer: committer
        )

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(await committer.prelaunchFailures == [.policyUnavailableOrChanged])
    }

    @Test("remote second policy mismatch persists prelaunch evidence")
    func remoteSecondPolicyMismatchPersistsPrelaunchEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let expected = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let changed = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [expected, changed]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [state, state]),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000226",
                target: target,
                policy: expected
            ),
            committer: committer
        )

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(await committer.prelaunchFailures == [.policyUnavailableOrChanged])
    }

    @Test("a cask dependency never falls through to an admitted formula rule")
    func crossKindIdentityDoesNotFallThrough() async throws {
        let identity = "homebrew/core/shared"
        let target = reference(.formula, identity)
        let caskDependency = reference(.cask, identity)
        let policy = try await makePolicyContext(
            formulae: rules(admission: .allowlist, allowed: [identity]),
            casks: rules(admission: .allowlist)
        )
        let state = try authoritativeState([])
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: try canonicalizeHomebrewPackageReferencesV1([
                    target, caskDependency,
                ])
            )
        )
        let collector = StateCollector(states: [state])
        let executor = FixedExecutor()
        let sink = ReportSink()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: collector,
            executor: executor,
            reportSink: sink
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000001")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictedMemberDenied)
        #expect(await executor.executionCount == 0)
        #expect(await sink.reports.map(\.outcome) == [.predictedMemberDenied])
    }

    @Test("a changed authoritative pre-state prevents mutation")
    func preStateDriftPreventsMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let initial = try authoritativeState([])
        let changed = try authoritativeState([
            stateEntry(target, marker: 0x11),
        ])
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let sink = ReportSink()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: StateCollector(states: [initial, changed]),
            executor: executor,
            reportSink: sink
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000002")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .preStateChanged)
        #expect(await executor.executionCount == 0)
        #expect(await sink.reports.map(\.outcome) == [.preStateChanged])
    }

    @Test("an admitted change outside the predicted closure is recorded as divergence")
    func admittedDivergenceIsRecorded() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let divergence = reference(.cask, "homebrew/cask/visual-studio-code")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([
            stateEntry(target, marker: 0x21),
            stateEntry(divergence, marker: 0x22),
        ])
        let executor = FixedExecutor()
        let sink = ReportSink()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: executor,
            reportSink: sink
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000003")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .executedWithAdmittedDivergence)
        #expect(await executor.executionCount == 1)
        #expect(result.report?.unexpectedChanges == [
            HomebrewContainmentChangeV1(
                reference: divergence,
                change: .added,
                admission: .admitted
            ),
        ])
    }

    @Test("a denied actual change is a breach and triggers no remediation operation")
    func deniedActualChangeIsBreachWithoutAutoUninstall() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let deniedDivergence = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open, prohibited: [deniedDivergence.identity]),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([
            stateEntry(target, marker: 0x31),
            stateEntry(deniedDivergence, marker: 0x32),
        ])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000004")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .containmentBreach)
        #expect(await executor.executionCount == 1)
        #expect(result.report?.unexpectedChanges == [
            HomebrewContainmentChangeV1(
                reference: deniedDivergence,
                change: .added,
                admission: .denied
            ),
        ])
    }

    @Test("scheduled reconciliation may remove an exact prohibited target")
    func scheduledReconciliationRemovesProhibitedTarget() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open, prohibited: [target.identity]),
            casks: rules(admission: .open)
        )
        let installed = try authoritativeState([
            stateEntry(target, marker: 0x33),
        ])
        let absent = try authoritativeState([])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .uninstall,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [installed, installed, absent]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeScheduled(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000104")!,
            operation: .uninstall,
            target: target
        )

        #expect(result.outcome == .executedContained)
        #expect(result.report?.unexpectedChanges == [])
        #expect(await executor.executionCount == 1)
    }

    @Test("scheduled formula install loses authority when it is no longer required")
    func scheduledInstallRechecksRequiredAuthority() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let required = try await makePolicyContext(
            formulae: rules(
                admission: .open,
                required: [target.identity]
            ),
            casks: rules(admission: .open)
        )
        let noLongerRequired = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let absent = try authoritativeState([])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [required, noLongerRequired]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [absent, absent]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeScheduled(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000105")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictedMemberDenied)
        #expect(await executor.executionCount == 0)
    }

    @Test("scheduled install enforces direct candidate licence admission")
    func scheduledInstallEnforcesCandidateLicenceAdmission() async throws {
        let target = reference(.formula, "homebrew/core/gpl-example")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open, required: [target.identity]),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"]
        )
        let absent = try authoritativeState([])
        let executor = FixedExecutor()
        let runner = CoordinatorLicenceEvidenceRunner()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [absent, absent]),
            executor: executor,
            reportSink: ReportSink(),
            licenceEvidenceCollector: HomebrewInstallCandidateLicenceEvidenceCollector(
                metadataRunner: runner,
                dependencyRunner: runner,
                now: { Date(timeIntervalSince1970: 1_786_499_323) }
            )
        )

        let result = try await coordinator.executeScheduled(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000106")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictedMemberDenied)
        #expect(await executor.executionCount == 0)
        #expect(await runner.metadataRequestCount == 1)
    }

    @Test("scheduled install enforces the exhaustive allowed-tap term")
    func scheduledInstallEnforcesAllowedTaps() async throws {
        let target = reference(.formula, "outside/tap/example")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open, required: [target.identity]),
            casks: rules(admission: .open),
            allowedTaps: ["homebrew/core"]
        )
        let absent = try authoritativeState([])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [absent]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeScheduled(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000107")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictedMemberDenied)
        #expect(await executor.executionCount == 0)
    }

    @Test("scheduled upgrade remains fail-closed before mutation")
    func scheduledUpgradeRemainsFailClosed() async throws {
        let target = reference(.formula, "homebrew/core/gpl-example")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"],
            allowedTaps: ["homebrew/core"]
        )
        let outdated = try authoritativeState([
            stateEntry(target, marker: 0x41, isOutdated: true),
        ])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: [outdated]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeScheduled(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000108")!,
            operation: .upgrade,
            target: target
        )

        #expect(result.outcome == .targetDenied)
        #expect(await executor.executionCount == 0)
    }

    @Test("failure to establish post-state is containment unknown")
    func missingPostStateIsContainmentUnknown() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000005")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(result.report?.postStateDigest == nil)
        #expect(await executor.executionCount == 1)
    }

    @Test("direct target denial performs no prediction or mutation")
    func targetDenialPerformsNoMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let collector = StateCollector(states: [try authoritativeState([])])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: collector,
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000006")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .targetDenied)
        #expect(await predictor.predictionCount == 0)
        #expect(await executor.executionCount == 0)
    }

    @Test("unavailable prediction performs no mutation")
    func unavailablePredictionPerformsNoMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: [try authoritativeState([])]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000007")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictionUnavailableOrAmbiguous)
        #expect(await executor.executionCount == 0)
    }

    @Test("a prediction that substitutes the operation is ambiguous and performs no mutation")
    func mismatchedPredictionPerformsNoMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .upgrade,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [try authoritativeState([])]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000b")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictionUnavailableOrAmbiguous)
        #expect(await executor.executionCount == 0)
    }

    @Test("a successful operation whose actual changes stay inside the plan is contained")
    func successfulContainedExecution() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([stateEntry(target, marker: 0x41)])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000008")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .executedContained)
        #expect(result.report?.unexpectedChanges == [])
    }

    @Test("an unavailable report sink preserves the closed local outcome")
    func unavailableReportSinkPreservesLocalOutcome() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([stateEntry(target, marker: 0x42)])
        let executor = FixedExecutor()
        let fixture = try ContainmentReportLatchDirectoryFixture()
        let latch = fixture.latch()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: executor,
            reportSink: UnavailableReportSink(),
            reportLatch: latch
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000011")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .executedContained)
        #expect(result.report?.outcome == .executedContained)
        #expect(result.reportDeliveryPending)
        #expect(await executor.executionCount == 1)
        #expect(try fixture.latch().pendingReport() == result.report)
    }

    @Test("an unavailable pending delivery prevents a later mutation")
    func unavailablePendingDeliveryPreventsLaterMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let executor = FixedExecutor()
        let latch = VolatileHomebrewContainmentReportLatch()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [state, state, state]),
            executor: executor,
            reportSink: UnavailableReportSink(),
            reportLatch: latch
        )

        let first = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000012")!,
            operation: .install,
            target: target
        )
        let second = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000013")!,
            operation: .uninstall,
            target: target
        )

        #expect(first.reportDeliveryPending)
        #expect(second == first)
        #expect(await executor.executionCount == 1)
    }

    @Test("a later local invocation cannot infer retained report provenance")
    func laterLocalInvocationCannotInferRetainedReportProvenance() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let executor = FixedExecutor()
        let latch = VolatileHomebrewContainmentReportLatch()
        let sink = SequencedReportSink(failures: [true, false, false])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [state, state, state, state, state, state]),
            executor: executor,
            reportSink: sink,
            reportLatch: latch
        )

        let first = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000014")!,
            operation: .install,
            target: target
        )
        let second = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000015")!,
            operation: .install,
            target: target
        )

        #expect(first.reportDeliveryPending)
        #expect(second == first)
        #expect(latch.pendingReport() == first.report)
        #expect(await sink.submissionCount == 1)
        #expect(await executor.executionCount == 1)
    }

    @Test("failed post-mutation refinement preserves durable unknown evidence")
    func failedRefinementPreservesUnknownEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let postState = try authoritativeState([stateEntry(target, marker: 0x43)])
        let executor = FixedExecutor()
        let latch = RefinementFailingReportLatch()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [preState, preState, postState]),
            executor: executor,
            reportSink: ReportSink(),
            reportLatch: latch
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000016")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(result.reportDeliveryPending)
        #expect(result.report?.outcome == .containmentUnknown)
        #expect(await executor.executionCount == 1)
        #expect(latch.pendingReport() == result.report)
    }

    @Test("a failed fixed operation still collects post-state and records contained failure")
    func failedContainedExecution() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let preState = try authoritativeState([])
        let collector = StateCollector(states: [preState, preState, preState])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: collector,
            executor: FixedExecutor(failing: true),
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000009")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .executionFailedContained)
        #expect(result.report?.postStateDigest != nil)
        #expect(await collector.collectionCount == 3)
    }

    @Test("unavailable policy fails closed before prediction or mutation")
    func unavailablePolicyFailsClosed() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let collector = StateCollector(states: [try authoritativeState([])])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(failing: true),
            predictor: predictor,
            stateCollector: collector,
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000a")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(result.report == nil)
        #expect(await predictor.predictionCount == 0)
        #expect(await collector.collectionCount == 0)
        #expect(await executor.executionCount == 0)
    }

    @Test("a stale-instance last-known-good cannot authorize offline containment")
    func staleInstancePolicyFailsBeforeMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let collector = StateCollector(states: [try authoritativeState([])])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: HomebrewPolicyEnforcementContextProvider {
                try await self.makePolicyContext(
                    formulae: self.rules(admission: .open),
                    casks: self.rules(admission: .open),
                    authorityInstanceId: "40000000-0000-4000-8000-000000000004"
                )
            },
            predictor: predictor,
            stateCollector: collector,
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000b")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(result.report == nil)
        #expect(await predictor.predictionCount == 0)
        #expect(await collector.collectionCount == 0)
        #expect(await executor.executionCount == 0)
    }

    @Test("policy authority is reacquired at every serialized operation boundary")
    func policyIsReacquiredAtEveryOperationBoundary() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let admitted = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let denied = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let provider = PolicyProvider(contexts: [admitted, admitted, denied])
        let predictor = PlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: provider,
            predictor: predictor,
            stateCollector: StateCollector(states: [state, state, state, state]),
            executor: executor,
            reportSink: ReportSink()
        )

        let first = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000c")!,
            operation: .install,
            target: target
        )
        let second = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000d")!,
            operation: .install,
            target: target
        )

        #expect(first.outcome == .executedContained)
        #expect(second.outcome == .targetDenied)
        #expect(await provider.requestCount == 3)
        #expect(await predictor.predictionCount == 1)
        #expect(await executor.executionCount == 1)
    }

    @Test("a policy transition during prediction is enforced before mutation")
    func policyTransitionDuringPredictionPreventsMutation() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let admitted = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let denied = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let executor = FixedExecutor()
        let provider = PolicyProvider(contexts: [admitted, denied])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: provider,
            predictor: PlanPredictor(
                plan: HomebrewDependencyPlanV2(
                    operation: .install,
                    target: target,
                    references: [target]
                )
            ),
            stateCollector: StateCollector(states: [
                try authoritativeState([]), try authoritativeState([]),
            ]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000e")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .predictedMemberDenied)
        #expect(result.report?.effectiveRevision == denied.effectiveRevision)
        #expect(await provider.requestCount == 2)
        #expect(await executor.executionCount == 0)
    }

    @Test("remote formula upgrade starts only from outdated state and commits its report")
    func remoteFormulaUpgradeUsesTypedPostcondition() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([
            stateEntry(target, marker: 0x11, isOutdated: true),
        ])
        let after = try authoritativeState([
            stateEntry(target, marker: 0x22, isOutdated: false),
        ])
        let executor = FixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, after]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000211")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .upgrade,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .executedContained)
        #expect(result.report?.operation == .upgrade)
        #expect(await executor.executionCount == 1)
        #expect(await committer.startCount == 1)
        #expect(await committer.decisionCount == 1)
        #expect(await committer.reportDeliveryCount == 1)
    }

    @Test(
        "remote cask upgrade authorization and postcondition follow the explicit policy",
        arguments: [
            ("latest", false, true, HomebrewCaskUpgradePolicyV1.skipSelfUpdating, false),
            ("latest", false, true, HomebrewCaskUpgradePolicyV1.includeSelfUpdating, true),
            ("self-updating", false, true, HomebrewCaskUpgradePolicyV1.skipSelfUpdating, false),
            ("self-updating", false, true, HomebrewCaskUpgradePolicyV1.includeSelfUpdating, true),
            ("current", false, false, HomebrewCaskUpgradePolicyV1.includeSelfUpdating, false),
            ("ordinary", true, true, HomebrewCaskUpgradePolicyV1.skipSelfUpdating, true),
            ("ordinary", true, true, HomebrewCaskUpgradePolicyV1.includeSelfUpdating, true),
        ]
    )
    func remoteCaskUpgradeUsesExplicitPolicy(
        _ shape: String,
        _ isOutdated: Bool,
        _ isOutdatedGreedy: Bool,
        _ caskUpgradePolicy: HomebrewCaskUpgradePolicyV1,
        _ isAuthorized: Bool
    ) async throws {
        let target = reference(.cask, "homebrew/cask/\(shape)")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([
            stateEntry(
                target,
                marker: 0x11,
                isOutdated: isOutdated,
                isOutdatedGreedy: isOutdatedGreedy
            ),
        ])
        let after = try authoritativeState([
            stateEntry(
                target,
                marker: 0x22,
                isOutdated: false,
                // `latest` and auto-updating casks remain greedily outdated
                // after a successful greedy upgrade.
                isOutdatedGreedy: shape == "ordinary" ? false : true
            ),
        ])
        let executor = FixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(
                states: isAuthorized ? [before, before, before, after] : [before]
            ),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000212")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .upgrade,
            target: target,
            caskUpgradePolicy: caskUpgradePolicy,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == (isAuthorized ? .executedContained : .targetDenied))
        #expect(await executor.executionCount == (isAuthorized ? 1 : 0))
        #expect(await executor.caskUpgradePolicies == (
            isAuthorized ? [caskUpgradePolicy] : []
        ))
    }

    @Test("remote greedy-only cask upgrade accepts unchanged retained inventory metadata")
    func remoteGreedyOnlyCaskUpgradeAcceptsUnchangedRetainedMetadata() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([
            stateEntry(target, marker: 0x31, isOutdatedGreedy: true),
        ])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, before]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000215",
                target: target,
                policy: policy,
                caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: RecordingRemoteCommitter()
        )

        #expect(result.outcome == .executedContained)
        #expect(await executor.executionCount == 1)
    }

    @Test("remote greedy-only cask upgrade rejects a removed target")
    func remoteGreedyOnlyCaskUpgradeRejectsRemovedTarget() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([
            stateEntry(target, marker: 0x32, isOutdatedGreedy: true),
        ])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, try authoritativeState([])]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000216",
                target: target,
                policy: policy,
                caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: RecordingRemoteCommitter()
        )

        #expect(result.outcome == .executionFailedContained)
        #expect(await executor.executionCount == 1)
    }

    @Test("remote ordinary-outdated cask upgrade rejects a still-outdated post-state under include policy")
    func remoteOrdinaryOutdatedCaskUpgradeRejectsStillOutdatedPostState() async throws {
        let target = reference(.cask, "homebrew/cask/ordinary")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([
            stateEntry(target, marker: 0x33, isOutdated: true, isOutdatedGreedy: true),
        ])
        let after = try authoritativeState([
            stateEntry(target, marker: 0x34, isOutdated: true, isOutdatedGreedy: true),
        ])
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, after]),
            executor: executor,
            reportSink: ReportSink()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000217",
                target: target,
                policy: policy,
                caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: RecordingRemoteCommitter()
        )

        #expect(result.outcome == .executionFailedContained)
        #expect(await executor.executionCount == 1)
    }

    @Test("remote cask upgrade without policy is denied before prediction or mutation")
    func remoteCaskUpgradeWithoutPolicyFailsClosed() async throws {
        let target = reference(.cask, "homebrew/cask/firefox")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([
            stateEntry(target, marker: 0x11, isOutdated: true),
        ])
        let executor = FixedExecutor()
        let predictor = PlanPredictor(plan: HomebrewDependencyPlanV2(
            operation: .upgrade,
            target: target,
            references: [target]
        ))
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: StateCollector(states: [before]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000213")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .upgrade,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(
            operation,
            committer: RecordingRemoteCommitter()
        )

        #expect(result.outcome == .targetDenied)
        #expect(await predictor.predictionCount == 0)
        #expect(await executor.executionCount == 0)
    }

    @Test("remote formula upgrade enforces direct candidate licence admission")
    func remoteUpgradeEnforcesCandidateLicenceAdmission() async throws {
        let target = reference(.formula, "homebrew/core/gpl-example")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"]
        )
        let outdated = try authoritativeState([
            stateEntry(target, marker: 0x51, isOutdated: true),
        ])
        let executor = CapturingFixedExecutor()
        let committer = RecordingRemoteCommitter()
        let runner = CoordinatorLicenceEvidenceRunner()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [
                outdated, outdated, outdated, outdated,
            ]),
            executor: executor,
            reportSink: ReportSink(),
            licenceEvidenceCollector: HomebrewInstallCandidateLicenceEvidenceCollector(
                metadataRunner: runner,
                dependencyRunner: runner,
                now: { Date(timeIntervalSince1970: 1_786_499_323) }
            )
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000213")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .upgrade,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .predictedMemberDenied)
        #expect(await executor.executionCount == 0)
        #expect(await runner.metadataRequestCount == 1)
    }

    @Test("remote formula upgrade enforces the exhaustive allowed-tap term")
    func remoteUpgradeEnforcesAllowedTaps() async throws {
        let target = reference(.formula, "outside/tap/example")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            allowedTaps: ["homebrew/core"]
        )
        let outdated = try authoritativeState([
            stateEntry(target, marker: 0x52, isOutdated: true),
        ])
        let predictor = PlanPredictor(failing: true)
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: StateCollector(states: [outdated]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000214")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .upgrade,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: RecordingRemoteCommitter())

        #expect(result.outcome == .targetDenied)
        #expect(await predictor.predictionCount == 0)
        #expect(await executor.executionCount == 0)
    }

    @Test("explicit remote uninstall bypasses install-candidate licence admission")
    func remoteUninstallBypassesCandidateLicenceAdmission() async throws {
        let target = reference(.formula, "homebrew/core/gpl-example")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"]
        )
        let installed = try authoritativeState([
            stateEntry(target, marker: 0x31),
        ])
        let absent = try authoritativeState([])
        let executor = CapturingFixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .uninstall,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [
                installed, installed, installed, installed, absent,
            ]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000212")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .uninstall,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .executedContained)
        #expect(result.report?.operation == .uninstall)
        #expect(await executor.executionCount == 1)
        #expect(await committer.startCount == 1)
        #expect(await committer.decisionCount == 1)
    }

    @Test("remote report receipt is journalled before latch clearance")
    func remoteReportDeliveryOrderingIsDurable() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x61)])
        let events = CoordinatorEventLog()
        let latch = OrderingReportLatch(events: events)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, after]),
            executor: FixedExecutor(),
            reportSink: OrderingReportSink(events: events),
            reportLatch: latch
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000231",
                target: target,
                policy: policy
            ),
            committer: OrderingRemoteCommitter(events: events)
        )

        #expect(!result.reportDeliveryPending)
        #expect(events.values == [
            "retain", "replace", "terminal", "submit", "delivery", "clear",
        ])
        #expect(latch.current == nil)
    }

    @Test("remote report delivery persistence failure keeps the latch")
    func remoteReportDeliveryPersistenceFailureKeepsLatch() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x62)])
        let events = CoordinatorEventLog()
        let latch = OrderingReportLatch(events: events)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, after]),
            executor: FixedExecutor(),
            reportSink: OrderingReportSink(events: events),
            reportLatch: latch
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000232",
                target: target,
                policy: policy
            ),
            committer: OrderingRemoteCommitter(events: events, failDelivery: true)
        )

        #expect(result.reportDeliveryPending)
        #expect(latch.current == result.report)
        #expect(events.values == [
            "retain", "replace", "terminal", "submit", "delivery",
        ])
    }

    @Test("remote report submission failure never advances or clears the journal")
    func remoteReportSubmissionFailureKeepsLatch() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x63)])
        let events = CoordinatorEventLog()
        let latch = OrderingReportLatch(events: events)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, after]),
            executor: FixedExecutor(),
            reportSink: OrderingReportSink(events: events, failing: true),
            reportLatch: latch
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(
                id: "10000000-0000-4000-8000-000000000233",
                target: target,
                policy: policy
            ),
            committer: OrderingRemoteCommitter(events: events)
        )

        #expect(result.reportDeliveryPending)
        #expect(latch.current == result.report)
        #expect(events.values == ["retain", "replace", "terminal", "submit"])
    }

    @Test("remote restart journals report delivery before latch clearance")
    func remoteRestartJournalsDeliveryBeforeClearance() async throws {
        let events = CoordinatorEventLog()
        let pending = try containmentReport(
            executionID: UUID(
                uuidString: "10000000-0000-4000-8000-000000000234"
            )!
        )
        let latch = OrderingReportLatch(events: events, report: pending)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(failing: true),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: []),
            executor: FixedExecutor(),
            reportSink: OrderingReportSink(events: events),
            reportLatch: latch
        )

        let result = try await coordinator.flushPendingReport(
            remoteCommitter: OrderingRemoteCommitter(events: events)
        )

        #expect(result == nil)
        #expect(events.values == ["submit", "delivery", "clear"])
        #expect(latch.current == nil)
    }

    @Test("accepted-start recovery never invokes a predictor or executor")
    func acceptedStartRecoveryNeverLaunchesAgain() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x78)])
        let committer = RecordingRemoteCommitter()
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: [after]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = remoteOperation(
            id: "10000000-0000-4000-8000-000000000244",
            target: target,
            policy: policy
        )
        let recovery = try HomebrewContainmentRemoteRecoveryContext(
            plan: HomebrewDependencyPlanV2(
                operation: .install, target: target, references: [target]
            ),
            preState: before
        )

        let result = try await coordinator.recoverRemoteStartAccepted(
            operation, recoveryContext: recovery, committer: committer
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(await executor.executionCount == 0)
        #expect(await committer.decisionCount == 1)
    }

    @Test("remote restart keeps the latch when delivery journalling fails")
    func remoteRestartDeliveryJournalFailureKeepsLatch() async throws {
        let events = CoordinatorEventLog()
        let pending = try containmentReport(
            executionID: UUID(
                uuidString: "10000000-0000-4000-8000-000000000235"
            )!
        )
        let latch = OrderingReportLatch(events: events, report: pending)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(failing: true),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: []),
            executor: FixedExecutor(),
            reportSink: OrderingReportSink(events: events),
            reportLatch: latch
        )

        let result = try await coordinator.flushPendingReport(
            remoteCommitter: OrderingRemoteCommitter(
                events: events,
                failDelivery: true
            )
        )

        #expect(result?.reportDeliveryPending == true)
        #expect(result?.report == pending)
        #expect(events.values == ["submit", "delivery"])
        #expect(latch.current == pending)
    }

    @Test("unproven restart provenance cannot submit or clear a retained report")
    func unprovenRestartProvenanceFailsClosed() async throws {
        let events = CoordinatorEventLog()
        let pending = try containmentReport(
            executionID: UUID(
                uuidString: "10000000-0000-4000-8000-000000000236"
            )!
        )
        let latch = OrderingReportLatch(events: events, report: pending)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(failing: true),
            predictor: PlanPredictor(failing: true),
            stateCollector: StateCollector(states: []),
            executor: FixedExecutor(),
            reportSink: OrderingReportSink(events: events),
            reportLatch: latch
        )

        let result = try await coordinator.flushPendingReport()

        #expect(result?.reportDeliveryPending == true)
        #expect(result?.report == pending)
        #expect(events.values.isEmpty)
        #expect(latch.current == pending)
    }

    @Test("remote formula upgrade refuses a target that is not outdated")
    func remoteFormulaUpgradeRequiresOutdatedPrecondition() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([
            stateEntry(target, marker: 0x11, isOutdated: false),
        ])
        let predictor = PlanPredictor(plan: HomebrewDependencyPlanV2(
            operation: .upgrade,
            target: target,
            references: [target]
        ))
        let executor = FixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: StateCollector(states: [state]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000212")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .upgrade,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .targetDenied)
        #expect(await predictor.predictionCount == 0)
        #expect(await executor.executionCount == 0)
        #expect(await committer.startCount == 0)
        #expect(await committer.decisionCount == 1)
    }

    @Test("a policy change after remote start acceptance prevents process launch")
    func remotePolicyChangeAfterStartPreventsLaunch() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let admitted = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let denied = try await makePolicyContext(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let executor = FixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [admitted, admitted, denied]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [state, state, state]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000213")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(admitted)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .predictedMemberDenied)
        #expect(await committer.startCount == 1)
        #expect(await executor.executionCount == 0)
        #expect(await committer.decisionCount == 1)
    }

    @Test("last-moment remote policy revalidation prevents output capture and launch")
    func lastMomentRemotePolicyChangePreventsOutputCapture() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let admitted = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let executor = CapturingFixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: ExhaustingPolicyProvider(contexts: [admitted, admitted, admitted]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [state, state, state, state]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000219")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(admitted)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .containmentUnknown)
        #expect(await executor.executionCount == 0)
        #expect(await committer.terminalFailures.isEmpty)
    }

    @Test("authoritative state drift after remote start acceptance prevents process launch")
    func remoteStateChangeAfterStartPreventsLaunch() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([])
        let changed = try authoritativeState([stateEntry(target, marker: 0x33)])
        let executor = FixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, changed]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000214")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .preStateChanged)
        #expect(await committer.startCount == 1)
        #expect(await executor.executionCount == 0)
        #expect(await committer.decisionCount == 1)
    }

    @Test("post-start state failure persists explicit terminal evidence")
    func postStartStateFailurePersistsTerminalEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let executor = FixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [state, state]),
            executor: executor,
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000216")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .containmentUnknown)
        #expect(result.report == nil)
        #expect(await executor.executionCount == 0)
        #expect(await committer.terminalFailures == [.authoritativeStateUnavailable])
    }

    @Test("post-start report reservation failure persists explicit terminal evidence")
    func postStartReservationFailurePersistsTerminalEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [state, state, state]),
            executor: FixedExecutor(),
            reportSink: ReportSink(),
            reportLatch: RetainFailingReportLatch()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000217")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .containmentUnknown)
        #expect(result.report == nil)
        #expect(await committer.terminalFailures == [
            .reportConstructionOrReservationUnavailable,
        ])
    }

    @Test("post-start policy read failure persists explicit terminal evidence")
    func postStartPolicyReadFailurePersistsTerminalEvidence() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: ExhaustingPolicyProvider(contexts: [policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [state, state, state]),
            executor: FixedExecutor(),
            reportSink: ReportSink()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000218")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .containmentUnknown)
        #expect(result.report == nil)
        #expect(await committer.terminalFailures == [.policyUnavailableOrChanged])
    }

    @Test("a failed remote journal decision leaves the final report latched")
    func failedRemoteDecisionPreservesReportLatch() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x44)])
        let fixture = try ContainmentReportLatchDirectoryFixture()
        let sink = ReportSink()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, after]),
            executor: FixedExecutor(),
            reportSink: sink,
            reportLatch: fixture.latch()
        )
        let operation = HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: "10000000-0000-4000-8000-000000000215")!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )

        let result = try await coordinator.executeRemote(
            operation,
            committer: DecisionFailingRemoteCommitter()
        )

        #expect(result.reportDeliveryPending)
        #expect(await sink.reports.isEmpty)
        #expect(try fixture.latch().pendingReport() == result.report)
    }

    @Test("a concurrent operation fails closed while one mutation boundary is active")
    func concurrentOperationFailsClosed() async throws {
        let target = reference(.formula, "homebrew/core/git")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let state = try authoritativeState([])
        let predictor = BlockingPlanPredictor(
            plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )
        )
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: predictor,
            stateCollector: StateCollector(states: [state, state, state]),
            executor: executor,
            reportSink: ReportSink()
        )
        let first = Task {
            try await coordinator.execute(
                executionID: UUID(uuidString: "10000000-0000-4000-8000-00000000000f")!,
                operation: .install,
                target: target
            )
        }
        await predictor.waitUntilEntered()

        await #expect(throws: HomebrewContainmentCoordinatorError.operationInProgress) {
            try await coordinator.execute(
                executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000010")!,
                operation: .uninstall,
                target: target
            )
        }
        await predictor.release()

        #expect(try await first.value.outcome == .executedContained)
        #expect(await executor.executionCount == 1)
    }

    private func reference(
        _ kind: HomebrewPackageKindV1,
        _ identity: String
    ) -> HomebrewPackageReferenceV1 {
        HomebrewPackageReferenceV1(kind: kind, identity: identity)
    }

    private func authoritativeState(
        _ entries: [HomebrewAuthoritativePackageState.Entry]
    ) throws -> HomebrewAuthoritativePackageState {
        try HomebrewAuthoritativePackageState(entries: entries)
    }

    private func stateEntry(
        _ reference: HomebrewPackageReferenceV1,
        marker: UInt8,
        isOutdated: Bool = false,
        isOutdatedGreedy: Bool = false
    ) -> HomebrewAuthoritativePackageState.Entry {
        HomebrewAuthoritativePackageState.Entry(
            reference: reference,
            contentDigest: Data(
                repeating: marker,
                count: Int(HomebrewContainmentReportV1Limits.digestBytes)
            ),
            isOutdated: isOutdated,
            isOutdatedGreedy: isOutdatedGreedy
        )
    }

    private func remoteUpgradeOperation(
        id: String,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1
    ) -> HomebrewContainmentRemoteOperation {
        HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: id)!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .upgrade,
            target: target,
            caskUpgradePolicy: caskUpgradePolicy,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )
    }

    private func makePolicyContext(
        formulae: EffectivePolicyRulesV2,
        casks: EffectivePolicyRulesV2,
        forbiddenLicences: [String]? = nil,
        allowedTaps: [String]? = nil,
        authorityInstanceId: String? = nil
    ) async throws -> PolicyEnforcementContext {
        let payload = EffectivePolicyPayloadV2(
            formulae: formulae,
            casks: casks,
            forbiddenLicences: forbiddenLicences,
            allowedTaps: allowedTaps
        )
        let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
        let privateKey = P256.Signing.PrivateKey()
        let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            privateKey.publicKey.x963Representation
        )
        let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
        let pinnedTrust = PolicyPinnedTrustV2(
            instanceId: "20000000-0000-4000-8000-000000000002",
            deviceId: "30000000-0000-4000-8000-000000000003",
            policyKeyEpoch: 7,
            policyRootPublicKey: publicKey,
            policyRootFingerprint: fingerprint
        )
        var envelope = EffectivePolicyEnvelopeV2(
            instanceId: pinnedTrust.instanceId,
            deviceId: pinnedTrust.deviceId,
            baselineRevision: 11,
            effectiveRevision: 13,
            signingKeyEpoch: pinnedTrust.policyKeyEpoch,
            issuedAt: 1_800_000_000,
            payload: payload,
            canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: payloadBytes))
            ),
            canonicalPayloadLength: UInt64(payloadBytes.count),
            signatures: [
                EffectivePolicySignatureV2(
                    epoch: pinnedTrust.policyKeyEpoch,
                    signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                            try privateKey.signature(for: Data()).rawRepresentation
                        )
                    )
                ),
            ]
        )
        envelope.signatures[0].signature = try DeviceAuthenticationProtocolV1
            .normalizeP1363Signature(
                EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                    try privateKey.signature(
                        for: EffectivePolicyProtocolV2.buildSignedBytes(envelope)
                    ).rawRepresentation
                )
            )
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: pinnedTrust,
            envelope: envelope
        )
        return try await PolicyTrustManager(
            store: TestPolicyStore(record: .valid(state))
        ).enforcementContext(authority: PolicyBootstrapAuthority(
            instanceId: authorityInstanceId ?? pinnedTrust.instanceId,
            deviceId: pinnedTrust.deviceId,
            activeDeviceKeyFingerprint: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                Data(repeating: 0x44, count: EffectivePolicyV2Generated.payloadDigestBytes)
            ),
            deviceAuthorityVersion: 1,
            canonicalOrigin: "https://control.brewmdm.example",
            expectedPolicyKeyEpoch: pinnedTrust.policyKeyEpoch
        ))
    }

    private func rules(
        admission: PolicyAdmissionV2,
        allowed: [String] = [],
        required: [String] = [],
        prohibited: [String] = []
    ) -> EffectivePolicyRulesV2 {
        EffectivePolicyRulesV2(
            admission: admission,
            allowed: allowed,
            required: required,
            prohibited: prohibited
        )
    }

    private func remoteOperation(
        id: String,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext
    ) -> HomebrewContainmentRemoteOperation {
        HomebrewContainmentRemoteOperation(
            operationID: UUID(uuidString: id)!,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            operation: .install,
            target: target,
            targetBinding: HomebrewContainmentRemoteTargetBinding(
                endpointID: "20000000-0000-4000-8000-000000000001",
                deviceKeyID: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: "fingerprint",
                authorityVersion: 1
            ),
            policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
        )
    }
}

private final class ProductionTapCompositionFixture: @unchecked Sendable {
    let recorder: CompositionTapEventRecorder
    let launcher = TapLaunchCounter()
    private let directory: ContainmentReportLatchDirectoryFixture
    private let policyProvider: PolicyProvider
    private let stateCollector: StateCollector
    private let reportSink = ReportSink()
    private let transport = CompositionTapTransport()
    private let bindingProvider: CompositionTapBindingProvider

    init(
        policy: PolicyEnforcementContext,
        state: HomebrewAuthoritativePackageState,
        offer: TapOperationOfferV1,
        crashAt: (TapAttemptBoundary, TapAttemptBoundaryPhase)?,
        policySequence: [PolicyEnforcementContext]? = nil,
        bindingSequence: [HomebrewContainmentRemoteTargetBinding]? = nil
    ) throws {
        directory = try ContainmentReportLatchDirectoryFixture()
        recorder = CompositionTapEventRecorder(crashAt: crashAt)
        policyProvider = PolicyProvider(contexts: policySequence ?? [policy])
        stateCollector = StateCollector(states: Array(repeating: state, count: 512))
        let offeredBinding = HomebrewContainmentRemoteTargetBinding(
            endpointID: offer.targetBinding.endpointId,
            deviceKeyID: offer.targetBinding.deviceKeyId,
            deviceKeyFingerprint: offer.targetBinding.deviceKeyFingerprint,
            authorityVersion: offer.targetBinding.authorityVersion
        )
        bindingProvider = CompositionTapBindingProvider(
            bindings: bindingSequence ?? [offeredBinding]
        )
    }

    var latch: DarwinHomebrewContainmentReportLatch { directory.latch() }

    func submittedReports() async -> [HomebrewContainmentReportV1] {
        await reportSink.reports
    }

    func makeWorker() -> TapOperationJournalWorker {
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: policyProvider,
            predictor: PlanPredictor(failing: true),
            stateCollector: stateCollector,
            executor: FixedExecutor(),
            tapExecutor: TapOperationExecutor(launcher: launcher),
            reportSink: reportSink,
            reportLatch: latch
        )
        return HomebrewRemoteOperationComposition.makeTapWorker(
            journalStore: DarwinTapOperationJournal(testDirectory: directory.path),
            client: HomebrewRemoteOperationClient(
                ports: transport.ports(), now: { 2 }, wait: { _ in }
            ),
            targetBindingProvider: bindingProvider,
            coordinator: coordinator,
            now: { 2 },
            recorder: recorder
        )
    }
}

private actor CompositionTapBindingProvider:
    HomebrewContainmentRemoteTargetBindingProviding
{
    private var bindings: [HomebrewContainmentRemoteTargetBinding]

    init(bindings: [HomebrewContainmentRemoteTargetBinding]) {
        self.bindings = bindings
    }

    func currentTargetBinding() throws -> HomebrewContainmentRemoteTargetBinding {
        guard !bindings.isEmpty else { throw TestBoundaryError.exhausted }
        return bindings.count == 1 ? bindings[0] : bindings.removeFirst()
    }
}

private final class CompositionTapEventRecorder:
    TapAttemptEventRecording, @unchecked Sendable
{
    private let lock = NSLock()
    private let crashAt: (TapAttemptBoundary, TapAttemptBoundaryPhase)?
    private var crashed = false
    private var next: UInt64 = 0
    private var stored: [TapAttemptBoundaryEvent] = []

    init(crashAt: (TapAttemptBoundary, TapAttemptBoundaryPhase)?) {
        self.crashAt = crashAt
    }

    func record(
        operationID: String, deliveryAttemptID: String,
        boundary: TapAttemptBoundary, phase: TapAttemptBoundaryPhase
    ) throws {
        try lock.withLock {
            next += 1
            stored.append(.init(
                operationID: operationID, deliveryAttemptID: deliveryAttemptID,
                sequence: next, boundary: boundary, phase: phase
            ))
            if !crashed, crashAt?.0 == boundary, crashAt?.1 == phase {
                crashed = true
                throw TapAttemptBoundaryInterruption.injected
            }
        }
    }

    var events: [TapAttemptBoundaryEvent] { lock.withLock { stored } }
}

private final class CompositionTapTransport: @unchecked Sendable {
    func ports() -> HomebrewRemoteOperationHTTPPorts {
        HomebrewRemoteOperationHTTPPorts(
            receiveOffer: { nil },
            acknowledge: { requestBytes in
                let request = try decodeOperationAcknowledgementRequestV1(requestBytes)
                return try compositionTapJSON([
                    "schemaId": "urn:brewmdm:protocol:operation-acknowledgement-receipt:v1",
                    "protocolVersion": 1,
                    "operationId": request.operationId,
                    "deliveryAttemptId": request.deliveryAttemptId,
                    "offerDigest": request.offerDigest,
                    "journalDigest": request.journalDigest,
                    "state": "acknowledged",
                    "acceptedAt": 2,
                ])
            },
            start: { requestBytes in
                let request = try decodeOperationStartRequestV1(requestBytes)
                return try compositionTapJSON([
                    "schemaId": "urn:brewmdm:protocol:operation-start-receipt:v1",
                    "protocolVersion": 1,
                    "operationId": request.operationId,
                    "deliveryAttemptId": request.deliveryAttemptId,
                    "offerDigest": request.offerDigest,
                    "state": "running",
                    "policyIdentity": [
                        "effectiveRevision": request.policyIdentity.effectiveRevision,
                        "authenticatedEnvelopeDigest": request.policyIdentity.authenticatedEnvelopeDigest,
                    ],
                    "acceptedAt": 2,
                ])
            },
            outputChunk: { _ in Data() },
            result: { requestBytes in
                let request = try decodeOperationResultV1(requestBytes)
                let manifestDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    try hashOperationV1(.outputManifest(request.outputManifest))
                )
                return try compositionTapJSON([
                    "schemaId": "urn:brewmdm:protocol:operation-result-receipt:v1",
                    "protocolVersion": 1,
                    "operationId": request.operationId,
                    "deliveryAttemptId": request.deliveryAttemptId,
                    "offerDigest": request.offerDigest,
                    "containmentReportDigest": request.containmentReportDigest,
                    "outputManifestDigest": manifestDigest,
                    "targetState": "succeeded",
                    "acceptedAt": 2,
                ])
            },
            failure: { requestBytes in
                let request = try decodeOperationFailureRequestV1(requestBytes)
                return try compositionTapJSON([
                    "schemaId": "urn:brewmdm:protocol:operation-failure-receipt:v1",
                    "protocolVersion": 1,
                    "operationId": request.operationId,
                    "deliveryAttemptId": request.deliveryAttemptId,
                    "offerDigest": request.offerDigest,
                    "journalDigest": request.journalDigest,
                    "stage": request.stage,
                    "failureReason": request.failureReason,
                    "targetState": "failed",
                    "acceptedAt": 2,
                ])
            }
        )
    }
}

private func compositionTapJSON(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(
        withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]
    )
}

private actor PlanPredictor: HomebrewDependencyPlanPredicting {
    private let plan: HomebrewDependencyPlanV2?
    private(set) var predictionCount = 0

    init(plan: HomebrewDependencyPlanV2) {
        self.plan = plan
    }

    init(failing: Bool) {
        plan = nil
    }

    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2 {
        predictionCount += 1
        guard let plan else { throw TestBoundaryError.unavailable }
        return plan
    }
}

private actor PolicyProvider: HomebrewPolicyEnforcementContextProviding {
    private var contexts: [PolicyEnforcementContext]
    private let failing: Bool
    private(set) var requestCount = 0

    init(contexts: [PolicyEnforcementContext]) {
        self.contexts = contexts
        failing = false
    }

    init(failing: Bool) {
        contexts = []
        self.failing = failing
    }

    func enforcementContext() throws -> PolicyEnforcementContext {
        requestCount += 1
        guard !failing, !contexts.isEmpty else { throw TestBoundaryError.exhausted }
        return contexts.count == 1 ? contexts[0] : contexts.removeFirst()
    }
}

private actor ExhaustingPolicyProvider: HomebrewPolicyEnforcementContextProviding {
    private var contexts: [PolicyEnforcementContext]

    init(contexts: [PolicyEnforcementContext]) {
        self.contexts = contexts
    }

    func enforcementContext() throws -> PolicyEnforcementContext {
        guard !contexts.isEmpty else { throw TestBoundaryError.exhausted }
        return contexts.removeFirst()
    }
}

private actor BlockingPlanPredictor: HomebrewDependencyPlanPredicting {
    private let plan: HomebrewDependencyPlanV2
    private let entered = AsyncStream<Void>.makeStream()
    private let released = AsyncStream<Void>.makeStream()

    init(plan: HomebrewDependencyPlanV2) {
        self.plan = plan
    }

    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2 {
        entered.continuation.yield()
        for await _ in released.stream { break }
        return plan
    }

    func waitUntilEntered() async {
        for await _ in entered.stream { break }
    }

    func release() {
        released.continuation.yield()
        released.continuation.finish()
    }
}

private actor StateCollector: HomebrewAuthoritativeStateCollecting {
    private var remainingStates: [HomebrewAuthoritativePackageState]
    private(set) var collectionCount = 0

    init(states: [HomebrewAuthoritativePackageState]) {
        remainingStates = states
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        collectionCount += 1
        guard !remainingStates.isEmpty else { throw TestBoundaryError.exhausted }
        return remainingStates.removeFirst()
    }
}

private actor FixedExecutor: HomebrewFixedOperationExecuting {
    private let failing: Bool
    private(set) var executionCount = 0
    private(set) var caskUpgradePolicies: [HomebrewCaskUpgradePolicyV1?] = []

    init(failing: Bool = false) {
        self.failing = failing
    }

    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) throws {
        executionCount += 1
        if failing {
            throw TestBoundaryError.unavailable
        }
    }

    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
    ) throws {
        caskUpgradePolicies.append(caskUpgradePolicy)
        executionCount += 1
        if failing {
            throw TestBoundaryError.unavailable
        }
    }
}

private actor TapLaunchCounter: TapOperationLaunching {
    private(set) var count = 0

    func launch(arguments _: [String], environment _: [String: String]) throws {
        count += 1
    }
}

private actor CapturingFixedExecutor: HomebrewFixedOperationOutputCapturing {
    private(set) var executionCount = 0

    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) throws {
        executionCount += 1
    }

    func executeCapturing(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) -> HomebrewOperationOutputCapture {
        executionCount += 1
        return HomebrewOperationOutputCapture(
            summary: OperationOutputSummaryV1(
                stdoutCategories: [], stderrCategories: [], termination: "succeeded"
            ),
            truncated: false,
            succeeded: true
        )
    }
}

private actor ReportSink: HomebrewContainmentReportSinking {
    private(set) var reports: [HomebrewContainmentReportV1] = []

    func submit(_ report: HomebrewContainmentReportV1) {
        reports.append(report)
    }
}

private final class CoordinatorEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] { lock.withLock { storage } }
    func append(_ value: String) { lock.withLock { storage.append(value) } }
}

private struct OrderingReportSink: HomebrewContainmentReportSinking {
    let events: CoordinatorEventLog
    let failing: Bool

    init(events: CoordinatorEventLog, failing: Bool = false) {
        self.events = events
        self.failing = failing
    }

    func submit(_ report: HomebrewContainmentReportV1) throws {
        events.append("submit")
        if failing { throw TestBoundaryError.unavailable }
    }
}

private final class OrderingReportLatch:
    HomebrewContainmentReportLatching, @unchecked Sendable
{
    private let lock = NSLock()
    private let events: CoordinatorEventLog
    private var report: HomebrewContainmentReportV1?

    init(
        events: CoordinatorEventLog,
        report: HomebrewContainmentReportV1? = nil
    ) {
        self.events = events
        self.report = report
    }

    var current: HomebrewContainmentReportV1? { lock.withLock { report } }
    func pendingReport() -> HomebrewContainmentReportV1? { current }
    func retain(_ report: HomebrewContainmentReportV1) {
        lock.withLock { self.report = report }
        events.append("retain")
    }
    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) {
        lock.withLock { report = successor }
        events.append("replace")
    }
    func clear(_ report: HomebrewContainmentReportV1) {
        lock.withLock { self.report = nil }
        events.append("clear")
    }
}

private struct OrderingRemoteCommitter:
    HomebrewContainmentRemoteExecutionCommitting
{
    let events: CoordinatorEventLog
    let failDelivery: Bool

    init(events: CoordinatorEventLog, failDelivery: Bool = false) {
        self.events = events
        self.failDelivery = failDelivery
    }

    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        HomebrewContainmentRemoteJournalAuthority(
            operationID: operationID,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            phase: .startAccepted
        )
    }
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        .remoteDecisionDurablyCommittedOrReplayed
    }
    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) {}
    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) {}
    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) {
        events.append("terminal")
    }
    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) throws {
        events.append("delivery")
        if failDelivery { throw TestBoundaryError.unavailable }
    }
}

private struct RetainFailingReportLatch: HomebrewContainmentReportLatching {
    func pendingReport() -> HomebrewContainmentReportV1? { nil }
    func retain(_ report: HomebrewContainmentReportV1) throws {
        throw TestBoundaryError.unavailable
    }
    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {
        throw TestBoundaryError.unavailable
    }
    func clear(_ report: HomebrewContainmentReportV1) throws {}
}

private actor RecordingRemoteCommitter: HomebrewContainmentRemoteExecutionCommitting {
    private(set) var startCount = 0
    private(set) var decisionCount = 0
    private(set) var terminalFailures: [HomebrewContainmentRemoteTerminalFailure] = []
    private(set) var prelaunchFailures: [HomebrewContainmentRemotePrelaunchFailure] = []
    private(set) var reportDeliveryCount = 0

    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) {
        startCount += 1
    }

    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        HomebrewContainmentRemoteJournalAuthority(
            operationID: operationID,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            phase: .startAccepted
        )
    }

    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        .remoteDecisionDurablyCommittedOrReplayed
    }

    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) {
        prelaunchFailures.append(context.failure)
    }

    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) {
        decisionCount += 1
        if case .failure(let context) = decision {
            terminalFailures.append(context.failure)
        }
    }

    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) {
        reportDeliveryCount += 1
    }
}

private struct DecisionFailingRemoteCommitter:
    HomebrewContainmentRemoteExecutionCommitting
{
    func acceptStart(_ context: HomebrewContainmentRemoteStartContext) {}
    func journalAuthority(
        for operationID: UUID
    ) -> HomebrewContainmentRemoteJournalAuthority {
        HomebrewContainmentRemoteJournalAuthority(
            operationID: operationID,
            deliveryAttemptID: remoteDeliveryAttemptID,
            canonicalOfferDigest: remoteOfferDigest,
            phase: .startAccepted
        )
    }
    func recoverPendingReport(
        executionID: UUID,
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        .remoteDecisionDurablyCommittedOrReplayed
    }
    func persistPrelaunchFailure(
        _ context: HomebrewContainmentRemotePrelaunchFailureContext
    ) {}
    func persistTerminalDecision(
        _ decision: HomebrewContainmentRemoteTerminalDecision
    ) throws {
        throw TestBoundaryError.unavailable
    }
    func persistReportDelivery(
        report: HomebrewContainmentReportV1,
        canonicalDigest: Data
    ) {}
}

private let remoteDeliveryAttemptID = UUID(
    uuidString: "40000000-0000-4000-8000-000000000001"
)!
private let remoteOfferDigest = Data(
    repeating: 0x55,
    count: Int(HomebrewContainmentReportV1Limits.digestBytes)
)

private func containmentReport(
    executionID: UUID
) throws -> HomebrewContainmentReportV1 {
    let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(
            repeating: 0x66,
            count: Int(HomebrewContainmentReportV1Limits.digestBytes)
        )
    )
    let report = HomebrewContainmentReportV1(
        executionId: executionID.uuidString.lowercased(),
        operation: .install,
        target: HomebrewPackageReferenceV1(
            kind: .formula,
            identity: "homebrew/core/git"
        ),
        effectiveRevision: 7,
        authenticatedEnvelopeDigest: digest,
        planDigest: digest,
        preStateDigest: digest,
        postStateDigest: nil,
        outcome: .containmentUnknown,
        unexpectedChanges: []
    )
    _ = try buildHomebrewContainmentReportBytesV1(report)
    return report
}

private struct UnavailableReportSink: HomebrewContainmentReportSinking {
    func submit(_ report: HomebrewContainmentReportV1) throws {
        throw TestBoundaryError.unavailable
    }
}

private actor SequencedReportSink: HomebrewContainmentReportSinking {
    private var failures: [Bool]
    private(set) var submissionCount = 0

    init(failures: [Bool]) {
        self.failures = failures
    }

    func submit(_ report: HomebrewContainmentReportV1) throws {
        submissionCount += 1
        guard !failures.isEmpty else { throw TestBoundaryError.exhausted }
        if failures.removeFirst() { throw TestBoundaryError.unavailable }
    }
}

private final class RefinementFailingReportLatch:
    HomebrewContainmentReportLatching, @unchecked Sendable
{
    private let lock = NSLock()
    private var report: HomebrewContainmentReportV1?

    func pendingReport() -> HomebrewContainmentReportV1? {
        lock.withLock { report }
    }

    func retain(_ report: HomebrewContainmentReportV1) throws {
        try lock.withLock {
            guard self.report == nil else { throw TestBoundaryError.unavailable }
            self.report = report
        }
    }

    func replace(
        _ current: HomebrewContainmentReportV1,
        with successor: HomebrewContainmentReportV1
    ) throws {
        throw TestBoundaryError.unavailable
    }

    func clear(_ report: HomebrewContainmentReportV1) throws {
        try lock.withLock {
            guard self.report == report else { throw TestBoundaryError.unavailable }
            self.report = nil
        }
    }
}

private final class ContainmentReportLatchDirectoryFixture: @unchecked Sendable {
    let path: String

    init() throws {
        path = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(
                path: "brewmdm-containment-report-latch-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
            .path
        try FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: false
        )
        guard chown(path, geteuid(), getegid()) == 0,
              chmod(path, S_IRWXU) == 0
        else {
            throw TestBoundaryError.unavailable
        }
    }

    func latch() -> DarwinHomebrewContainmentReportLatch {
        DarwinHomebrewContainmentReportLatch(
            testDirectory: path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private actor TestPolicyStore: PolicyTrustStore {
    private var record: PolicyTrustStoreRecord

    init(record: PolicyTrustStoreRecord) {
        self.record = record
    }

    func transaction<Result: Sendable>(
        _ body: @Sendable (PolicyTrustStoreRecord) throws
            -> PolicyTrustStoreMutation<Result>
    ) async throws -> Result {
        switch try body(record) {
        case .noChange(let result):
            return result
        case .replace(let state, let result):
            record = .valid(state)
            return result
        }
    }
}

private actor CoordinatorLicenceEvidenceRunner: HomebrewCommandRunning,
    HomebrewDependencyCommandRunning
{
    private(set) var metadataRequestCount = 0

    func run(_ command: HomebrewCommand) throws -> HomebrewCommandOutput {
        guard case .formulaMetadata(let identities) = command,
              identities == ["homebrew/core/gpl-example"]
        else { throw TestBoundaryError.unavailable }
        metadataRequestCount += 1
        let body = #"{"formulae":[{"name":"gpl-example","tap":"homebrew/core","full_name":"homebrew/core/gpl-example","desc":null,"homepage":null,"versions":{"stable":"1"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false,"license":"GPL-3.0-only"}],"casks":[]}"#
        return HomebrewCommandOutput(stdout: Data(body.utf8))
    }

    func dependencies(
        for formula: String,
        observation: HomebrewDependencyObservation
    ) throws -> HomebrewCommandOutput {
        guard formula == "homebrew/core/gpl-example", observation == .declared else {
            throw TestBoundaryError.unavailable
        }
        return HomebrewCommandOutput(stdout: Data())
    }
}

private enum TestBoundaryError: Error {
    case exhausted
    case unavailable
}
