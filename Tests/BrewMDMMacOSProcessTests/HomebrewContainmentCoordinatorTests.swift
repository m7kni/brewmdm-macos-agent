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

    @Test("an install from a trusted tap that is not cloned adds it from the signed remote first")
    func installAddsTrustedTapBeforePrediction() async throws {
        let target = reference(.formula, "acme/tools/widget")
        let fixture = try await trustedTapFixture(target: target, signed: [signedTap()])

        let result = try await fixture.coordinator.execute(
            executionID: UUID(), operation: .install, target: target
        )

        #expect(result.outcome == .executedContained)
        #expect(await fixture.launcher.launches == [["tap", "acme/tools", "https://github.com/acme/homebrew-tools"]])
        #expect(await fixture.executor.executionCount == 1)
    }

    @Test("a tap is not added unless the signed policy trusts it at that remote", arguments: [
        "not-trusted", "remote-names-another-tap", "installed-from-another-remote", "mirror-refused",
    ])
    func installDoesNotAddUntrustedTap(situation: String) async throws {
        let target = reference(.formula, "acme/tools/widget")
        let signed: [TapTrustEntryV1] = switch situation {
        case "not-trusted": [signedTap(identity: "acme/other", remote: "https://github.com/acme/homebrew-other")]
        case "remote-names-another-tap": [signedTap(remote: "https://github.com/evil/homebrew-tools")]
        default: [signedTap()]
        }
        let fixture = try await trustedTapFixture(
            target: target, signed: signed,
            installed: situation == "installed-from-another-remote"
                ? .remote("https://github.com/evil/homebrew-tools") : .notInstalled,
            mirror: RecordingMirrorAdmission(decision: .noMirror, localPermitted: situation != "mirror-refused")
        )

        let result = try await fixture.coordinator.execute(
            executionID: UUID(), operation: .install, target: target
        )

        #expect(result.outcome != .executedContained)
        #expect(await fixture.launcher.launches.isEmpty)
        #expect(await fixture.executor.executionCount == 0)
    }

    private func signedTap(
        identity: String = "acme/tools", remote: String = "https://github.com/acme/homebrew-tools"
    ) -> TapTrustEntryV1 {
        TapTrustEntryV1(identity: identity, remote: remote, sources: ["allowed-policy"])
    }

    private func trustedTapFixture(
        target: HomebrewPackageReferenceV1,
        signed: [TapTrustEntryV1],
        installed: HomebrewInstalledTapRemote = .notInstalled,
        mirror: any HomebrewMirrorAdmitting = NoHomebrewMirrorAdmission()
    ) async throws -> TrustedTapFixture {
        var policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        policy.tapTrust = signed
        let absent = try authoritativeState([])
        let present = try authoritativeState([stateEntry(target, marker: 0x31)])
        let launcher = RecordingCoordinatorTapLauncher()
        let executor = FixedExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: TapGatedPlanPredictor(
                plan: HomebrewDependencyPlanV2(operation: .install, target: target, references: [target]),
                launcher: launcher
            ),
            // Before the tap, after it, immediately before launch, and after.
            stateCollector: StateCollector(states: [absent, absent, absent, present]),
            executor: executor,
            tapExecutor: TapOperationExecutor(launcher: launcher),
            tapEligibility: ManagedTapEligibility(installedRemote: { _ in installed }),
            reportSink: ReportSink(),
            mirrorAdmission: mirror
        )
        return TrustedTapFixture(coordinator: coordinator, launcher: launcher, executor: executor)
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
            reportSink: ReportSink(), reportLatch: latchDirectory.latch(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: sink,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: sink,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: sink,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            ),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
                // `latest` remains greedily outdated; a concrete-version
                // `auto_updates` cask clears the flag after a greedy upgrade.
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
            greedyCaskArtifactObserver: ChangedGreedyCaskArtifactObserver(),
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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

        let requiresLaunchWitness = isAuthorized && !isOutdated && isOutdatedGreedy
        #expect(result.outcome == (requiresLaunchWitness ? .containmentUnknown : (isAuthorized ? .executedContained : .targetDenied)))
        #expect(await executor.executionCount == (isAuthorized ? 1 : 0))
        #expect(await executor.caskUpgradePolicies == (
            isAuthorized ? [caskUpgradePolicy] : []
        ))
    }

    @Test("remote greedy-only cask no-op is not contained when its installed app bytes are unchanged")
    func remoteGreedyOnlyCaskNoOpIsNotContainedWhenInstalledAppBytesAreUnchanged() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([
            stateEntry(target, marker: 0x31, isOutdated: false, isOutdatedGreedy: true),
        ])
        let executor = UnchangedWitnessExecutor()
        let diagnostics = RecordingGreedyCaskArtifactDiagnosticEmitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, before, before, before, before]),
            executor: executor,
            greedyCaskArtifactObserver: DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root),
            greedyCaskArtifactDiagnosticEmitter: diagnostics,
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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

        #expect(result.outcome == .executionFailedContained)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .unchanged)
        #expect(diagnostics.statuses == [.unchanged])
        #expect(await executor.launchBoundCalls == 1)
    }

    @Test("remote greedy-only cask upgrade with a non-production witness remains unknown")
    func remoteGreedyOnlyCaskUpgradeRecordsChangedInstalledAppBytes() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        let state = try authoritativeState([
            stateEntry(target, marker: 0x31, isOutdatedGreedy: true),
        ])
        let executor = FileMutatingExecutor(file: fixture.executable)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [state, state, state, state, state, state, state]),
            executor: executor,
            greedyCaskArtifactObserver: ChangedGreedyCaskArtifactObserver(),
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000218",
                target: target,
                policy: policy,
                caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: RecordingRemoteCommitter()
        )

        // A test-only executor cannot claim the production launch-bound contract.
        // The concrete POSIX-spawner mutation proof lives with its implementation.
        #expect(result.outcome == .containmentUnknown)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .unavailable)
    }

    @Test("greedy witness starts after remote revalidation work and not before it")
    func greedyWitnessStartsAfterRemoteRevalidationWork() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        let state = try authoritativeState([
            stateEntry(target, marker: 0x31, isOutdatedGreedy: true),
        ])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: BundleMutatingPolicyProvider(
                context: policy, file: fixture.executable, mutateOnRequest: 3
            ),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [state, state, state, state]),
            executor: FixedExecutor(),
            greedyCaskArtifactObserver: DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root),
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000220",
                target: target, policy: policy, caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: RecordingRemoteCommitter()
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .unavailable)
    }

    @Test("remote greedy-only cask upgrade with unavailable installed-artifact evidence refuses before start")
    func remoteGreedyOnlyCaskUpgradeWithUnavailableArtifactEvidenceIsUnknown() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        let state = try authoritativeState([
            stateEntry(target, marker: 0x31, isOutdatedGreedy: true),
        ])
        let executor = FixedExecutor()
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [state, state, state, state]),
            executor: executor,
            greedyCaskArtifactObserver: UnavailableGreedyCaskArtifactObserver(),
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000219",
                target: target,
                policy: policy,
                caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: committer
        )

        #expect(result.outcome == .predictionUnavailableOrAmbiguous)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .unavailable)
        #expect(await executor.executionCount == 0)
        #expect(await committer.startCount == 0)
    }

    @Test("greedy cask artifact observer rejects Caskroom disagreement and escaping bundle links")
    func greedyCaskArtifactObserverRejectsCaskroomDisagreementAndEscapingBundleLinks() throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let disagreement = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { disagreement.remove() }
        try disagreement.pointCaskroomLink(at: disagreement.root.appendingPathComponent("other.app"))
        #expect(
            DarwinHomebrewGreedyCaskArtifactObserver(prefix: disagreement.root).observe(target: target)
                == .unavailable
        )

        let escapingLink = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { escapingLink.remove() }
        try escapingLink.addEscapingBundleLink()
        #expect(
            DarwinHomebrewGreedyCaskArtifactObserver(prefix: escapingLink.root).observe(target: target)
                == .unavailable
        )

        let parentSwap = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { parentSwap.remove() }
        try parentSwap.replaceContentsWithExternalLink()
        #expect(
            DarwinHomebrewGreedyCaskArtifactObserver(prefix: parentSwap.root).observe(target: target)
                == .unavailable
        )
    }

    @Test("greedy cask artifact observer bounds an oversized bundle manifest")
    func greedyCaskArtifactObserverBoundsAnOversizedBundleManifest() throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        try fixture.addRegularFiles(count: 4_096)

        #expect(
            DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root).observe(target: target)
                == .unavailable
        )
    }

    @Test("greedy cask artifact observer bounds receipt metadata before parsing")
    func greedyCaskArtifactObserverBoundsReceiptMetadataBeforeParsing() throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        try fixture.writeOversizedReceipt()

        #expect(
            DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root).observe(target: target)
                == .unavailable
        )
    }

    @Test("greedy cask artifact manifest is independent of directory enumeration order")
    func greedyCaskArtifactManifestIsIndependentOfDirectoryEnumerationOrder() throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let observer = DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root)
        try fixture.writeOrderedFiles(["z", "a"])
        let first = observer.observe(target: target)
        try fixture.writeOrderedFiles(["a", "z"])
        let second = observer.observe(target: target)

        guard case let .available(firstDigest) = first,
              case let .available(secondDigest) = second else {
            Issue.record("both enumeration orders must produce available evidence")
            return
        }
        #expect(firstDigest == secondDigest)
    }

    @Test("greedy cask artifact observer rejects unreviewed receipts, multiple versions, and traversal entries")
    func greedyCaskArtifactObserverRejectsUnsupportedReceiptAndTraversalShapes() throws {
        let target = reference(.cask, "homebrew/cask/latest")

        let unsupportedReceipt = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { unsupportedReceipt.remove() }
        try unsupportedReceipt.writeReceipt(
            #"{"source":{"tap":"homebrew/cask","version":"latest"},"uninstall_artifacts":[{"app":["Example.app"]},{"binary":["example"]}]}"#
        )
        #expect(
            DarwinHomebrewGreedyCaskArtifactObserver(prefix: unsupportedReceipt.root).observe(target: target)
                == .unavailable
        )

        let multipleVersions = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { multipleVersions.remove() }
        try multipleVersions.addAdditionalCaskroomVersion("previous")
        #expect(
            DarwinHomebrewGreedyCaskArtifactObserver(prefix: multipleVersions.root).observe(target: target)
                == .unavailable
        )

        let traversalFailure = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { traversalFailure.remove() }
        try traversalFailure.addUnsupportedTraversalEntry()
        #expect(
            DarwinHomebrewGreedyCaskArtifactObserver(prefix: traversalFailure.root).observe(target: target)
                == .unavailable
        )
    }

    @Test("greedy cask artifact observer detects root and parent replacement during observation")
    func greedyCaskArtifactObserverDetectsLocationReplacementDuringObservation() throws {
        let target = reference(.cask, "homebrew/cask/latest")

        let rootReplacement = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { rootReplacement.remove() }
        let rootObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: rootReplacement.root,
            beforeFinalStabilityCheck: { _ = try? rootReplacement.replaceRootPath() }
        )
        #expect(rootObserver.observe(target: target) == .unavailable)

        let caskroomReplacement = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { caskroomReplacement.remove() }
        let caskroomObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: caskroomReplacement.root,
            beforeFinalStabilityCheck: { _ = try? caskroomReplacement.replaceCaskroomPath() }
        )
        #expect(caskroomObserver.observe(target: target) == .unavailable)

        let metadataReplacement = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { metadataReplacement.remove() }
        let metadataObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: metadataReplacement.root,
            beforeFinalStabilityCheck: { _ = try? metadataReplacement.replaceMetadataPath() }
        )
        #expect(metadataObserver.observe(target: target) == .unavailable)
    }

    @Test(
        "greedy cask artifact observer detects internal-link and metadata replacement during observation"
    )
    func greedyCaskArtifactObserverDetectsLinkAndMetadataReplacementDuringObservation() throws {
        let target = reference(.cask, "homebrew/cask/latest")

        let linkReplacement = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { linkReplacement.remove() }
        try linkReplacement.addInternalBundleLink()
        let linkObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: linkReplacement.root,
            beforeManifest: { _ = try? linkReplacement.replaceInternalBundleLinkWithEscape() }
        )
        #expect(linkObserver.observe(target: target) == .unavailable)

        let metadataReplacement = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { metadataReplacement.remove() }
        let metadataObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: metadataReplacement.root,
            beforeFinalStabilityCheck: { _ = try? metadataReplacement.rewriteConfig() }
        )
        #expect(metadataObserver.observe(target: target) == .unavailable)
    }

    @Test("greedy cask observer produces available stable and changing artifact evidence")
    func greedyCaskArtifactObserverProducesAvailableStableAndChangingEvidence() throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let observer = DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root)

        guard case let .available(first) = observer.observe(target: target) else {
            Issue.record("valid fixture must produce an available control observation")
            return
        }
        guard case let .available(second) = observer.observe(target: target) else {
            Issue.record("unchanged valid fixture must stay available")
            return
        }
        #expect(first == second)

        try Data("changed".utf8).write(to: fixture.executable, options: .atomic)
        guard case let .available(changed) = observer.observe(target: target) else {
            Issue.record("covered executable mutation must remain observable")
            return
        }
        #expect(changed != first)
    }

    @Test("greedy cask observer supports bounded contained internal links")
    func greedyCaskArtifactObserverSupportsContainedInternalLinks() throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        try fixture.addSupportedInternalLinks()
        let observer = DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root)
        guard case let .available(before) = observer.observe(target: target) else {
            Issue.record("supported contained link graph must be available")
            return
        }
        try Data("mutate".utf8).write(to: fixture.frameworkPython, options: .atomic)
        guard case let .available(after) = observer.observe(target: target) else {
            Issue.record("supported contained link graph must remain available after a terminal change")
            return
        }
        #expect(before != after)
    }

    @Test("greedy cask observer rejects contained-link escapes and cycles")
    func greedyCaskArtifactObserverRejectsContainedLinkEscapesAndCycles() throws {
        let target = reference(.cask, "homebrew/cask/latest")
        for shape in ["absolute", "escape", "chained-escape", "self", "cycle", "over-limit"] {
            let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
            defer { fixture.remove() }
            switch shape {
            case "absolute": try fixture.addLink("Contents/MacOS/absolute", target: "/tmp/outside")
            case "escape": try fixture.addLink("Contents/MacOS/escape", target: "../../../outside")
            case "chained-escape":
                try fixture.addLink("Contents/MacOS/chained-escape", target: "contained")
                try fixture.addLink("Contents/MacOS/contained", target: "../../../outside")
            case "self": try fixture.addLink("Contents/MacOS/self", target: "self")
            case "cycle":
                try fixture.addLink("Contents/MacOS/first", target: "second")
                try fixture.addLink("Contents/MacOS/second", target: "first")
            default: try fixture.addLinkChain(65)
            }
            #expect(
                DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root).observe(target: target) == .unavailable,
                "shape=\(shape)"
            )
        }
        let permitted = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { permitted.remove() }
        try permitted.addLinkChain(64)
        guard case .available = DarwinHomebrewGreedyCaskArtifactObserver(prefix: permitted.root).observe(target: target) else {
            Issue.record("a contained link chain at the expansion bound must remain available")
            return
        }
    }

    @Test("greedy cask observer detects late file and link mutations")
    func greedyCaskArtifactObserverDetectsLateFileAndLinkMutations() throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let file = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { file.remove() }
        let fileHit = LockedFlag()
        let inodeBefore = try file.inode(of: file.executable)
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: file.root, beforeFinalStabilityCheck: {
            fileHit.set()
            try? file.overwriteSameLengthExecutable(with: Data("afterx".utf8))
        }).observe(target: target) == .unavailable)
        #expect(fileHit.value)
        #expect(try file.inode(of: file.executable) == inodeBefore)

        let link = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { link.remove() }
        try link.addSupportedInternalLinks()
        let linkHit = LockedFlag()
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: link.root, beforeFinalStabilityCheck: {
            linkHit.set()
            try? link.retargetLink("Contents/Frameworks/Python.framework/Python", to: "Versions/3.14/Python")
        }).observe(target: target) == .unavailable)
        #expect(linkHit.value)

        let targetFile = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { targetFile.remove() }
        try targetFile.addSupportedInternalLinks()
        let targetFileHit = LockedFlag()
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: targetFile.root, beforeFinalStabilityCheck: {
            targetFileHit.set()
            try? Data("mutate".utf8).write(to: targetFile.frameworkPython, options: .atomic)
        }).observe(target: target) == .unavailable)
        #expect(targetFileHit.value)
    }

    @Test("greedy cask observer rejects unbound and escaping wrapper executables")
    func greedyCaskArtifactObserverRejectsUnboundAndEscapingWrapperExecutables() throws {
        let target = reference(.cask, "homebrew/cask/latest")

        let oneElement = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { oneElement.remove() }
        try oneElement.writeReceiptWithWrapper(["example"])
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: oneElement.root).observe(target: target) == .unavailable)

        let escaping = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { escaping.remove() }
        try escaping.writeReceiptWithWrapper([
            "example", ["executable": escaping.appBundle.path + "/Contents/MacOS/../../outside"],
        ])
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: escaping.root).observe(target: target) == .unavailable)
    }

    @Test("greedy cask observer detects same-inode generation, version, and staging-link races")
    func greedyCaskArtifactObserverDetectsGenerationVersionAndStagingLinkRaces() throws {
        let target = reference(.cask, "homebrew/cask/latest")

        let generation = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { generation.remove() }
        let generationHit = LockedFlag()
        let generationObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: generation.root,
            beforeFinalStabilityCheck: {
                generationHit.set()
                try? generation.mutateCaskDirectoryInPlace()
            }
        )
        #expect(generationObserver.observe(target: target) == .unavailable)
        #expect(generationHit.value)

        let version = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { version.remove() }
        let versionHit = LockedFlag()
        let versionObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: version.root,
            beforeFinalStabilityCheck: {
                versionHit.set()
                try? version.addAdditionalCaskroomVersion("second")
            }
        )
        #expect(versionObserver.observe(target: target) == .unavailable)
        #expect(versionHit.value)

        let staging = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { staging.remove() }
        let stagingHit = LockedFlag()
        let stagingObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: staging.root,
            beforeFinalStabilityCheck: {
                stagingHit.set()
                try? staging.replaceStagingLink()
            }
        )
        #expect(stagingObserver.observe(target: target) == .unavailable)
        #expect(stagingHit.value)
    }

    @Test("greedy cask observer accepts a physical temporary path but refuses a symlink prefix")
    func greedyCaskArtifactObserverPreservesPhysicalPaths() throws {
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let target = reference(.cask, "homebrew/cask/latest")
        let physical = DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root)
        guard case .available = physical.observe(target: target) else {
            Issue.record("the physical prefix and absolute staging link must agree")
            return
        }

        let alias = fixture.root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
        let indirect = DarwinHomebrewGreedyCaskArtifactObserver(prefix: alias)
        #expect(indirect.observe(target: target) == .unavailable)
    }

    @Test("greedy cask paths must identify the actual bundle on this volume", arguments: ["k", "\u{212A}"])
    func greedyCaskArtifactObserverChecksAlternateSpellings(spelling: String) throws {
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let observer = DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root)
        let target = reference(.cask, "homebrew/cask/latest")
        let original = fixture.appBundle.path
        let alternate = original.replacingOccurrences(of: "-K-", with: "-\(spelling)-")
        try #require(!alternate.utf8.elementsEqual(original.utf8))
        var expected = stat()
        var actual = stat()
        try #require(lstat(original, &expected) == 0)
        let sameBundle = lstat(alternate, &actual) == 0
            && actual.st_dev == expected.st_dev && actual.st_ino == expected.st_ino
        let control = observer.observe(target: target)
        try #require(control != .unavailable)
        let wanted: HomebrewGreedyCaskArtifactObservation = sameBundle ? control : .unavailable

        try fixture.replaceStagingLink(with: alternate)
        #expect(observer.observe(target: target) == wanted)
        try fixture.replaceStagingLink(with: original)
        try fixture.writeReceiptWithWrapper(["example", ["executable": alternate + "/Contents/MacOS/example"]])
        #expect(observer.observe(target: target) == wanted)

        try fixture.writeReceiptWithWrapper(["example", ["executable": fixture.executable.path]])
        let alias = fixture.root.appendingPathComponent("alias.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.appBundle)
        try fixture.replaceStagingLink(with: alias.path)
        #expect(observer.observe(target: target) == .unavailable)
    }

    @Test("greedy cask manifest covers distinct filenames and uses volume lookup for contained links")
    func greedyCaskArtifactManifestUsesDirectoryEntries() throws {
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let observer = DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root)
        let target = reference(.cask, "homebrew/cask/latest")
        let parent = fixture.executable.deletingLastPathComponent().path
        let first = parent + "/K"
        let second = parent + "/\u{212A}"
        try Data("first".utf8).write(to: URL(fileURLWithPath: first))
        let file = open(second, O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR)
        if file >= 0 {
            try #require(close(file) == 0)
        } else {
            let failure = errno
            try #require(failure == EEXIST)
        }
        try fixture.addLink("Contents/MacOS/other", target: "\u{212A}")
        let before = observer.observe(target: target)
        try #require(before != .unavailable)
        try Data("changed".utf8).write(to: URL(fileURLWithPath: second))
        let after = observer.observe(target: target)
        #expect(after != .unavailable && after != before)

        var info = stat()
        let exists = lstat(parent + "/EXAMPLE", &info) == 0
        try fixture.addLink("Contents/MacOS/mixed", target: "EXAMPLE")
        #expect((observer.observe(target: target) != .unavailable) == exists)
    }

    @Test("manifest keys preserve directory entry bytes independently of the volume")
    func manifestPathKeys() {
        typealias Observer = DarwinHomebrewGreedyCaskArtifactObserver
        let names = ["Contents/K", "Contents/\u{212A}"]
        #expect(Set(names.map(Observer.manifestKey)).count == 2)
        #expect(!Observer.safeGreedyCaskArtifactName("Contents/\u{301}tool"))
        #expect(Observer.safeGreedyCaskArtifactName("\u{301}tool"))
    }

    @Test("the manifest retains separate records for distinct directory entry bytes")
    func manifestRecordSpellings() throws {
        typealias Observer = DarwinHomebrewGreedyCaskArtifactObserver
        var state = Observer.ManifestState()
        let paths = ["Contents/K", "Contents/\u{212A}"]
        for (offset, path) in paths.enumerated() {
            let identity = Observer.FileIdentity(
                device: 1, inode: UInt64(offset + 1), mode: S_IFREG, size: 1,
                modifiedAt: timespec(), changedAt: timespec()
            )
            try state.append(.init(path: path, kind: .file, identity: identity, payload: Data([UInt8(offset)])))
        }
        #expect(state.records.count == 2)
        for (offset, path) in paths.enumerated() {
            #expect(state.records[Data(path.utf8)]?.payload == Data([UInt8(offset)]))
        }
    }

    @Test("a combining mark begins a new component in a contained relative link")
    func greedyCaskArtifactLeadingMark() throws {
        let fixture = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { fixture.remove() }
        let file = fixture.appBundle.appendingPathComponent("Contents/\u{301}tool")
        try Data("test".utf8).write(to: file)
        try fixture.addLink("Contents/MacOS/tool", target: "../\u{301}tool")
        let observer = DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root)
        #expect(observer.observe(target: reference(.cask, "homebrew/cask/latest")) != .unavailable)
    }

    @Test("greedy cask observer requires a canonical absolute staging link")
    func greedyCaskArtifactObserverRequiresCanonicalAbsoluteStagingLink() throws {
        let target = reference(.cask, "homebrew/cask/latest")

        let absolute = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { absolute.remove() }
        guard case .available = DarwinHomebrewGreedyCaskArtifactObserver(prefix: absolute.root)
            .observe(target: target)
        else {
            Issue.record("the native absolute staging link must remain available")
            return
        }

        let relative = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { relative.remove() }
        try relative.replaceStagingLink(with: "../../Applications/Example.app")
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: relative.root).observe(target: target)
            == .unavailable)

        let ambiguous = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { ambiguous.remove() }
        try ambiguous.replaceStagingLink(with: ambiguous.root.appendingPathComponent(
            "Applications/./Example.app"
        ).path)
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: ambiguous.root).observe(target: target)
            == .unavailable)
    }

    @Test("greedy cask observer bounds physical depth")
    func greedyCaskArtifactObserverBoundsPhysicalDepth() throws {
        let target = reference(.cask, "homebrew/cask/latest")

        let permitted = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { permitted.remove() }
        try permitted.addNestedDirectories(componentLength: 8, depth: 62)
        guard case .available = DarwinHomebrewGreedyCaskArtifactObserver(prefix: permitted.root)
            .observe(target: target)
        else {
            Issue.record("a physical path at the depth bound must remain available")
            return
        }

        let deep = try GreedyCaskFilesystemFixture(cask: "latest")
        defer { deep.remove() }
        try deep.addNestedDirectories(componentLength: 8, depth: 63)
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: deep.root).observe(target: target)
            == .unavailable)
    }

    @Test("launch-bound changed witness permits a greedy flag cleared by upgrade")
    func launchBoundChangedWitnessPermitsClearedGreedyFlag() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        let before = try authoritativeState([stateEntry(target, marker: 0x31, isOutdatedGreedy: true)])
        let after = try authoritativeState([stateEntry(target, marker: 0x32)])
        let executor = ChangedWitnessExecutor()
        let stateCollector = StateCollector(states: [before, before, before, before, after])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: .init(operation: .upgrade, target: target, references: [target])),
            stateCollector: stateCollector,
            executor: executor,
            greedyCaskArtifactObserver: AvailableGreedyCaskArtifactObserver(),
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000221",
                target: target, policy: policy, caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: RecordingRemoteCommitter()
        )

        #expect(result.outcome == .executedContained)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .changed)
        #expect(await executor.launchBoundCalls == 1)
        #expect(await stateCollector.collectionCount == 5)
        #expect(await stateCollector.lastCollectedState == after)
    }

    @Test("concrete-version auto_updates cask accepts a changed launch-bound witness when its greedy flag clears")
    func concreteVersionAutoUpdatesCaskAcceptsChangedLaunchBoundWitnessWhenGreedyFlagClears() async throws {
        let target = reference(.cask, "homebrew/cask/auto_updates")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        let before = try authoritativeState([stateEntry(target, marker: 0x41, isOutdatedGreedy: true)])
        let after = try authoritativeState([
            stateEntry(target, marker: 0x42, isOutdated: false, isOutdatedGreedy: false),
        ])
        let executor = ChangedWitnessExecutor()
        let stateCollector = StateCollector(states: [before, before, before, before, after])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: .init(operation: .upgrade, target: target, references: [target])),
            stateCollector: stateCollector,
            executor: executor,
            greedyCaskArtifactObserver: AvailableGreedyCaskArtifactObserver(),
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000223",
                target: target, policy: policy, caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: RecordingRemoteCommitter()
        )

        #expect(result.outcome == .executedContained)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .changed)
        #expect(await executor.launchBoundCalls == 1)
        #expect(await stateCollector.collectionCount == 5)
        #expect(await stateCollector.lastCollectedState == after)
    }

    @Test("admitted remote formula install launches with the mirror environment after admission")
    func admittedRemoteFormulaInstallLaunchesWithTheMirrorEnvironment() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x51)])
        let executor = MirrorEnvironmentRecordingExecutor()
        let environment = [
            "HOMEBREW_API_DOMAIN": "https://mirror.internal.example:8443/homebrew/api",
            "HOMEBREW_ARTIFACT_DOMAIN": "https://10.20.30.40/homebrew/v2",
            "HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK": "1",
        ]
        let operation = remoteOperation(id: "10000000-0000-4000-8000-000000000284", target: target, policy: policy)
        let grant = try await verifiedMirrorAdmission(for: operation)
        let admission = RecordingMirrorAdmission(decision: .admitted(grant), networkBoundary: .mirror(grant.boundary))
        let committer = RecordingRemoteCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
            stateCollector: StateCollector(states: [before, before, before, before, after]),
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: admission,
            managedConfiguration: NoHomebrewManagedConfiguration(),
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .executedContained)
        #expect(await executor.environments == [environment])
        #expect(await committer.startCount == 1)
        let requests = await admission.requests
        #expect(requests.count == 1)
        #expect(requests.first?.operationID == "10000000-0000-4000-8000-000000000284")
        #expect(requests.first?.offerDigest == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(remoteOfferDigest))
        #expect(requests.first?.target == target)
        #expect(await admission.boundaryRequests == [true])
    }

    @Test("mirror grant expiry during output preparation records a terminal refusal without launching")
    func mirrorGrantExpiresDuringPostStartPreparation() async throws {
        let directory = try ContainmentReportLatchDirectoryFixture()
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let operation = remoteOperation(id: "10000000-0000-4000-8000-000000000304", target: target, policy: policy)
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x51)])
        let clock = MirrorGrantFixtureClock()
        let grant = try await verifiedMirrorAdmission(for: operation, clock: clock)
        let executor = MirrorEnvironmentRecordingExecutor()
        let committer = RecordingRemoteCommitter(onBeginCapture: { clock.set(MirrorGrantFixture.expiresAt) })
        let latch = directory.latch()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
            stateCollector: StateCollector(states: [before, before, before, before, after]),
            executor: executor, reportSink: ReportSink(), reportLatch: latch,
            mirrorAdmission: RecordingMirrorAdmission(decision: .admitted(grant), networkBoundary: .mirror(grant.boundary)),
            managedConfiguration: NoHomebrewManagedConfiguration(),
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .targetDenied)
        #expect(result.mirrorRefusal?.rawValue == "mirror-admission-refused")
        #expect(await committer.startCount == 1)
        #expect(await committer.prelaunchFailures.isEmpty)
        #expect(await executor.environments.isEmpty)
        #expect(await executor.plainCalls == 0)
        #expect(await committer.capturedTerminations == ["io-failed"])
        #expect(await committer.reportDeliveryCount == 1)
        #expect(await committer.resultDeliveryCount == 1)
        #expect(try latch.pendingReport() == nil)
    }

    @Test("a remote operation whose mirror boundary cannot be established refuses before any brew run")
    func unavailableMirrorBoundaryRefusesRemoteOperationBeforeAnyBrewRun() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let executor = MirrorEnvironmentRecordingExecutor()
        let committer = RecordingRemoteCommitter()
        let predictor = PlanPredictor(plan: .init(operation: .install, target: target, references: [target]))
        let stateCollector = StateCollector(states: [before, before, before, before])
        let admission = RecordingMirrorAdmission(decision: .unavailable, networkBoundary: .unavailable)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: predictor,
            stateCollector: stateCollector,
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: admission,
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        _ = try await coordinator.executeRemote(
            remoteOperation(id: "10000000-0000-4000-8000-000000000290", target: target, policy: policy),
            committer: committer
        )

        #expect(await committer.prelaunchFailures == [.mirrorAdmissionUnavailable])
        #expect(await committer.startCount == 0)
        // Neither the state reads nor prediction ran a brew child.
        #expect(await stateCollector.collectionCount == 0)
        #expect(await predictor.predictionCount == 0)
        #expect(await admission.requests.isEmpty)
        #expect(await admission.boundaryRequests == [true])
        #expect(await executor.environments.isEmpty)
    }

    @Test("a mirror-assigned Mac refuses a remote cask install before any brew run")
    func mirrorBoundaryRefusesRemoteCaskInstall() async throws {
        let target = reference(.cask, "homebrew/cask/firefox")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let executor = MirrorEnvironmentRecordingExecutor()
        let committer = RecordingRemoteCommitter()
        let stateCollector = StateCollector(states: [before, before, before, before])
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
            stateCollector: stateCollector,
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: RecordingMirrorAdmission(
                decision: .noMirror,
                networkBoundary: .mirror(try MirrorBoundaryFixture.boundary())
            ),
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        _ = try await coordinator.executeRemote(
            remoteOperation(id: "10000000-0000-4000-8000-000000000291", target: target, policy: policy),
            committer: committer
        )

        #expect(await committer.prelaunchFailures == [.mirrorAdmissionRefused])
        #expect(await committer.startCount == 0)
        #expect(await stateCollector.collectionCount == 0)
        #expect(await executor.environments.isEmpty)
    }

    @Test("an admission that does not match the boundary prediction ran under never launches")
    func admissionOutsideThePredictionBoundaryNeverLaunches() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let other = try MirrorBoundaryFixture.boundary(apiBaseURL: "https://other.internal.example/homebrew/api")
        let operation = remoteOperation(id: "10000000-0000-4000-8000-000000000292", target: target, policy: policy)
        let grant = try await verifiedMirrorAdmission(for: operation)
        for boundary in [HomebrewNetworkBoundary.publicDefault, .mirror(other)] {
            let executor = MirrorEnvironmentRecordingExecutor()
            let committer = RecordingRemoteCommitter()
            let coordinator = HomebrewContainmentCoordinator(
                policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
                predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
                stateCollector: StateCollector(states: [before, before, before, before]),
                executor: executor,
                reportSink: ReportSink(),
                mirrorAdmission: RecordingMirrorAdmission(
                    decision: .admitted(grant), networkBoundary: boundary
                ),
                managedConfiguration: NoHomebrewManagedConfiguration(),
                brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
            )

            _ = try await coordinator.executeRemote(operation, committer: committer)

            #expect(await committer.prelaunchFailures == [.mirrorAdmissionUnavailable])
            #expect(await committer.startCount == 0)
            #expect(await executor.environments.isEmpty)
        }
    }

    @Test("a new assignment with the same URLs cannot authorise a formula predicted under the old assignment",
          arguments: [false, true])
    func mirrorAdmissionMustMatchThePredictionAssignment(_ assignmentChanged: Bool) async throws {
        let directory = try ContainmentReportLatchDirectoryFixture()
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let operation = remoteOperation(id: "10000000-0000-4000-8000-000000000301", target: target, policy: policy)
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x51)])
        let first = try MirrorBoundaryFixture.assignment()
        var assignment = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(first)
        if assignmentChanged {
            assignment.assignmentRevision += 1
            assignment.assignmentId = "018f3f66-2bd9-7b70-8000-000000000102"
        }
        let selected = try HomebrewMirrorAssignmentProtocolV1.encodeAssignment(assignment)
        let store = DarwinHomebrewMirrorAssignmentStore(directory: directory.path)
        let transport = MirrorAssignmentChangeTransport(first: first, selected: selected, formulaName: target.identity)
        let executor = MirrorEnvironmentRecordingExecutor()
        let committer = RecordingRemoteCommitter()
        let identity = HomebrewMirrorEndpointIdentity(
            instanceID: assignment.instanceId, deviceID: operation.targetBinding.endpointID
        )
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
            stateCollector: StateCollector(states: [before, before, before, before, after]),
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: HomebrewMirrorAdmissionGate(
                transport: transport, store: store,
                formulaMetadata: try RecordingFormulaMetadataReader(bottles: ["arm64_golden_gate": String(repeating: "a", count: 64)]),
                identity: { identity },
                trustReader: { { try MirrorGrantFixture.pinned(instanceID: identity.instanceID, deviceID: identity.deviceID) } },
                bottleTag: { "arm64_golden_gate" }, now: { Date(timeIntervalSince1970: 1_800_000_000) }
            ),
            managedConfiguration: NoHomebrewManagedConfiguration(),
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(try store.load()?.assignment == selected)
        if assignmentChanged {
            #expect(result.outcome == .containmentUnknown)
            #expect(await committer.prelaunchFailures == [.mirrorAdmissionUnavailable])
            #expect(await committer.startCount == 0)
            #expect(await executor.environments.isEmpty)
            #expect(await executor.plainCalls == 0)
        } else {
            #expect(result.outcome == .executedContained)
            #expect(await committer.prelaunchFailures.isEmpty)
            #expect(await committer.startCount == 1)
            #expect(await executor.environments == [MirrorBoundaryFixture.admissionEnvironment])
        }
    }

    @Test("an admitted offer for an object Homebrew would not pour on this Mac ends the remote install before start")
    func mirrorOfferMustBeTheBottleHomebrewWouldPour() async throws {
        let directory = try ContainmentReportLatchDirectoryFixture()
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let operation = remoteOperation(id: "10000000-0000-4000-8000-000000000302", target: target, policy: policy)
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x52)])
        let raw = try MirrorBoundaryFixture.assignment()
        let assignment = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(raw)
        let store = DarwinHomebrewMirrorAssignmentStore(directory: directory.path)
        // The control plane offers and would admit the object whose SHA-256 is all "a".
        let transport = MirrorAssignmentChangeTransport(first: raw, selected: raw, formulaName: target.identity)
        // The mirror's own metadata, which Homebrew installs from, names another bottle.
        let metadata = try RecordingFormulaMetadataReader(bottles: ["arm64_golden_gate": String(repeating: "b", count: 64)])
        let executor = MirrorEnvironmentRecordingExecutor()
        let committer = RecordingRemoteCommitter()
        let identity = HomebrewMirrorEndpointIdentity(
            instanceID: assignment.instanceId, deviceID: operation.targetBinding.endpointID
        )
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy]),
            predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
            stateCollector: StateCollector(states: [before, before, before, before, after]),
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: HomebrewMirrorAdmissionGate(
                transport: transport, store: store, formulaMetadata: metadata,
                identity: { identity }, trustReader: { { throw TestBoundaryError.unavailable } },
                bottleTag: { "arm64_golden_gate" }, now: { Date(timeIntervalSince1970: 1_800_000_000) }
            ),
            managedConfiguration: NoHomebrewManagedConfiguration(),
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        let result = try await coordinator.executeRemote(operation, committer: committer)

        #expect(result.outcome == .targetDenied)
        #expect(await committer.prelaunchFailures == [.mirrorAdmissionRefused])
        #expect(await committer.startCount == 0)
        #expect(await executor.environments.isEmpty)
        #expect(await executor.plainCalls == 0)
        let selectedBoundary = try MirrorBoundaryFixture.boundary()
        #expect(await metadata.boundaries == [selectedBoundary])
    }

    @Test("a local operation whose mirror boundary cannot be established runs no brew prediction")
    func unavailableMirrorBoundaryRefusesLocalOperation() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let executor = MirrorEnvironmentRecordingExecutor()
        let predictor = PlanPredictor(plan: .init(operation: .install, target: target, references: [target]))
        let admission = RecordingMirrorAdmission(decision: .noMirror, networkBoundary: .unavailable)
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: predictor,
            stateCollector: StateCollector(states: [before, before, before, before]),
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: admission,
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000293")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(await predictor.predictionCount == 0)
        #expect(await executor.environments.isEmpty)
        #expect(await executor.plainCalls == 0)
        // A local run has no operation to converge for: durable state only.
        #expect(await admission.boundaryRequests == [false])
    }

    @Test("under a mirror, a managed configuration that demands attestations refuses a remote install before any brew run")
    func mirrorBoundaryRefusesAManagedAttestationDemand() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        for configuration in [
            ["HOMEBREW_VERIFY_ATTESTATIONS": "1"],
            // A Homebrew setting outside the permitted vocabulary.
            ["HOMEBREW_NO_INSTALL_FROM_API": "1"],
        ] {
            let executor = MirrorEnvironmentRecordingExecutor()
            let committer = RecordingRemoteCommitter()
            let stateCollector = StateCollector(states: [before, before, before, before])
            let boundary = try MirrorBoundaryFixture.boundary()
            let admission = RecordingMirrorAdmission(decision: .unavailable, networkBoundary: .mirror(boundary))
            let coordinator = HomebrewContainmentCoordinator(
                policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
                predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
                stateCollector: stateCollector,
                executor: executor,
                reportSink: ReportSink(),
                mirrorAdmission: admission,
                managedConfiguration: FixedManagedConfiguration(environment: configuration),
                brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
            )

            _ = try await coordinator.executeRemote(
                remoteOperation(id: "10000000-0000-4000-8000-000000000294", target: target, policy: policy),
                committer: committer
            )

            #expect(await committer.prelaunchFailures == [.mirrorAdmissionRefused])
            #expect(await committer.startCount == 0)
            #expect(await stateCollector.collectionCount == 0)
            #expect(await admission.requests.isEmpty)
            #expect(await executor.environments.isEmpty)
        }
    }

    @Test("under a mirror, a brew.env that would replace the boundary refuses a remote install before any brew run")
    func mirrorBoundaryRefusesABrewEnvironmentThatLeavesTheBoundary() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let executor = MirrorEnvironmentRecordingExecutor()
        let committer = RecordingRemoteCommitter()
        let stateCollector = StateCollector(states: [before, before, before, before])
        let boundary = try MirrorBoundaryFixture.boundary()
        let admission = RecordingMirrorAdmission(decision: .unavailable, networkBoundary: .mirror(boundary))
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
            stateCollector: stateCollector,
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: admission,
            managedConfiguration: NoHomebrewManagedConfiguration(),
            brewEnvironmentFiles: FixedBrewEnvironmentFiles(result: .init(file: .prefix, reason: .unpermittedLine))
        )

        _ = try await coordinator.executeRemote(
            remoteOperation(id: "10000000-0000-4000-8000-000000000296", target: target, policy: policy),
            committer: committer
        )

        #expect(await committer.prelaunchFailures == [.mirrorAdmissionRefused])
        #expect(await committer.startCount == 0)
        #expect(await stateCollector.collectionCount == 0)
        #expect(await admission.requests.isEmpty)
        #expect(await executor.environments.isEmpty)
    }

    @Test("under a mirror, a secret binding that names another Homebrew setting is denied and nothing launches")
    func mirrorBoundaryDeniesAWideningSecretBinding() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x51)])
        let operation = remoteOperation(id: "10000000-0000-4000-8000-000000000295", target: target, policy: policy)
        let grant = try await verifiedMirrorAdmission(for: operation)
        for (name, launches) in [("HOMEBREW_NO_INSTALL_FROM_API", false), ("HOMEBREW_GITHUB_API_TOKEN", true)] {
            let executor = MirrorEnvironmentRecordingExecutor()
            let committer = RecordingRemoteCommitter()
            let coordinator = HomebrewContainmentCoordinator(
                policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
                predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
                stateCollector: StateCollector(states: [before, before, before, before, after]),
                executor: executor,
                reportSink: ReportSink(),
                endpointSecrets: FixedEndpointSecrets(context: try MirrorSecretFixture.context(binding: name)),
                mirrorAdmission: RecordingMirrorAdmission(
                    decision: .admitted(grant), networkBoundary: .mirror(grant.boundary)
                ),
                managedConfiguration: NoHomebrewManagedConfiguration(),
                brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
            )

            let result = try await coordinator.executeRemote(operation, committer: committer)

            // Secrets arrive only after the start, so the denial is a report.
            #expect(await committer.startCount == 1)
            if launches {
                #expect(result.outcome == .executedContained)
                let environments = await executor.environments
                #expect(environments.count == 1)
                #expect(environments.first?[name] == MirrorSecretFixture.value)
                #expect(environments.first?["HOMEBREW_API_DOMAIN"] == MirrorBoundaryFixture.apiBaseURL)
            } else {
                #expect(result.outcome == .targetDenied)
                #expect(await executor.environments.isEmpty)
            }
        }
    }

    @Test("withdrawn mirror assignment does not turn an in-flight formula install into an online install")
    func withdrawnMirrorAssignmentStopsRemoteFormulaInstallBeforeStart() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x51)])
        let executor = MirrorEnvironmentRecordingExecutor()
        let committer = RecordingRemoteCommitter()
        let admission = RecordingMirrorAdmission(
            decision: .noMirror,
            networkBoundary: .mirror(try MirrorBoundaryFixture.boundary())
        )
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
            stateCollector: StateCollector(states: [before, before, before, before, after]),
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: admission,
            managedConfiguration: NoHomebrewManagedConfiguration(),
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        let result = try await coordinator.executeRemote(
            remoteOperation(id: "10000000-0000-4000-8000-000000000297", target: target, policy: policy),
            committer: committer
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(await committer.prelaunchFailures == [.mirrorAdmissionUnavailable])
        #expect(await committer.startCount == 0)
        #expect(await executor.environments.isEmpty)
        #expect(await executor.plainCalls == 0)
    }

    @Test("worker recovery cannot run a mirror-bound formula delivery publicly after withdrawal")
    func withdrawnMirrorAssignmentStillRefusesRecoveredDelivery() async throws {
        let directory = try ContainmentReportLatchDirectoryFixture()
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let after = try authoritativeState([stateEntry(target, marker: 0x51)])
        let offer = try buildOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000298",
            deliveryAttemptId: "40000000-0000-4000-8000-000000000298",
            requestDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(remoteOfferDigest),
            targetBinding: .init(
                endpointId: "20000000-0000-4000-8000-000000000001",
                deviceKeyId: "30000000-0000-4000-8000-000000000001",
                deviceKeyFingerprint: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(remoteOfferDigest),
                authorityVersion: 1
            ),
            operation: .install, target: target,
            policyIdentity: .init(
                effectiveRevision: policy.effectiveRevision,
                authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest
            ),
            offeredAt: 100, leaseExpiresAt: 101
        ))
        let client = HomebrewRemoteOperationClient(ports: .init(
            receiveOffer: { nil },
            acknowledge: { _ in
                Issue.record("recovered mirror-bound delivery must not request start authority")
                throw TestBoundaryError.unavailable
            },
            start: { _ in
                Issue.record("recovered mirror-bound delivery must not request start")
                throw TestBoundaryError.unavailable
            },
            outputChunk: { _ in Data() }, result: { _ in Data() },
            failure: { try workerFailureReceipt(for: $0) }
        ), now: { 100 }, wait: { _ in })
        let journal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path)
        let seedCommitter = HomebrewRemoteOperationJournalCommitter(journal: journal, client: client, now: { 100 })
        let operation = try seedCommitter.persistReceivedOffer(offer)
        let interruptedJournal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path) { boundary in
            if case .beforeJournalReplace = boundary { throw HomebrewRemoteOperationJournalError.unavailable }
        }
        let interruptedCommitter = HomebrewRemoteOperationJournalCommitter(
            journal: interruptedJournal, client: client, now: { 100 }
        )
        let raw = try MirrorBoundaryFixture.assignment()
        let assignment = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(raw)
        let identity = HomebrewMirrorEndpointIdentity(instanceID: assignment.instanceId, deviceID: offer.targetBinding.endpointId)
        let executor = MirrorEnvironmentRecordingExecutor()
        let plan = HomebrewDependencyPlanV2(operation: .install, target: target, references: [target])
        let latch = directory.latch()
        func coordinator(_ transport: MirrorWithdrawalTransport, _ predictor: PlanPredictor) -> HomebrewContainmentCoordinator {
            HomebrewContainmentCoordinator(
                policyProvider: PolicyProvider(contexts: [policy]), predictor: predictor,
                stateCollector: StateCollector(states: [before, before, before, before, after]),
                executor: executor, reportSink: ReportSink(), reportLatch: latch,
                mirrorAdmission: HomebrewMirrorAdmissionGate(
                    transport: transport, store: DarwinHomebrewMirrorAssignmentStore(directory: directory.path),
                    formulaMetadata: RecordingFormulaMetadataReader(answer: .failure(RecordingFormulaMetadataReader.Unanswered())),
                    identity: { identity }, trustReader: { { throw TestBoundaryError.unavailable } },
                    now: { Date(timeIntervalSince1970: 1_800_000_000) }
                ),
                managedConfiguration: NoHomebrewManagedConfiguration(),
                brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
            )
        }

        let firstPrediction = PlanPredictor(plan: plan)
        let first = coordinator(MirrorWithdrawalTransport(initialAssignment: raw), firstPrediction)
        // Keep the received offer when the first refusal would replace it.
        await #expect(throws: HomebrewRemoteOperationJournalError.unavailable) {
            try await first.executeRemote(operation, committer: interruptedCommitter)
        }
        #expect(await firstPrediction.predictionCount == 1)
        let interrupted = try #require(try journal.read())
        #expect(try decodeOperationJournalRecordV1(interrupted.record).phase == "received")
        let store = DarwinHomebrewMirrorAssignmentStore(directory: directory.path)
        #expect(try store.load()?.assignment == raw)

        let retryPrediction = PlanPredictor(plan: plan)
        let unassigned = MirrorWithdrawalTransport()
        let authority = MirrorRecoveryAuthority(binding: operation.targetBinding, policy: operation.policyIdentity)
        let recoveredJournal = DarwinHomebrewRemoteOperationJournal(testDirectory: directory.path)
        let committer = HomebrewRemoteOperationJournalCommitter(journal: recoveredJournal, client: client, now: { 100 })
        let worker = HomebrewRemoteOperationWorker(
            client: client, committer: committer,
            runner: HomebrewContainmentRemoteOperationAdapter(
                invocationGate: DarwinHomebrewContainmentInvocationGate(
                    testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
                ),
                reportLatch: latch, targetBindingProvider: authority,
                policyRefresher: authority, policyIdentityProvider: authority,
                runner: coordinator(unassigned, retryPrediction), committer: committer
            )
        )
        #expect(await worker.runCycle() == .immediateRepoll)
        #expect(await retryPrediction.predictionCount == 0)
        #expect(await executor.environments.isEmpty)
        #expect(await executor.plainCalls == 0)
        let terminal = try #require(try recoveredJournal.read())
        let refusal = try decodeOperationFailureRequestV1(try #require(terminal.failureRequest))
        #expect(refusal.failureReason == "mirror-admission-unavailable")
        #expect(refusal.offerDigest == offer.offerDigest)
        #expect(terminal.startRequest == nil)
        #expect(terminal.failureReceipt != nil)
        let cleared = try #require(try store.load())
        #expect(cleared.assignment == nil)
        #expect(cleared.clearedBody != nil)
        #expect(!cleared.clearedDelivered)

        let independentPrediction = PlanPredictor(plan: plan)
        let independent = RecordingRemoteCommitter()
        let result = try await coordinator(unassigned, independentPrediction).executeRemote(
            remoteOperation(id: "10000000-0000-4000-8000-000000000299", target: target, policy: policy),
            committer: independent
        )
        #expect(result.outcome == .executedContained)
        #expect(await independent.startCount == 1)
        #expect(await executor.environments == [[:]])
    }

    @Test("refused or unreachable mirror admission ends a remote formula install before start")
    func refusedOrUnreachableMirrorAdmissionEndsRemoteInstallBeforeStart() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        for (decision, failure) in [
            (HomebrewMirrorAdmissionDecision.refused, HomebrewContainmentRemotePrelaunchFailure.mirrorAdmissionRefused),
            (.unavailable, .mirrorAdmissionUnavailable),
        ] {
            let executor = MirrorEnvironmentRecordingExecutor()
            let committer = RecordingRemoteCommitter()
            let coordinator = HomebrewContainmentCoordinator(
                policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
                predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
                stateCollector: StateCollector(states: [before, before, before, before]),
                executor: executor,
                reportSink: ReportSink(),
                mirrorAdmission: RecordingMirrorAdmission(decision: decision, networkBoundary: .mirror(try MirrorBoundaryFixture.boundary())),
                managedConfiguration: NoHomebrewManagedConfiguration(),
                brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
            )

            _ = try await coordinator.executeRemote(
                remoteOperation(id: "10000000-0000-4000-8000-000000000285", target: target, policy: policy),
                committer: committer
            )

            #expect(await committer.prelaunchFailures == [failure])
            #expect(await committer.startCount == 0)
            #expect(await executor.environments.isEmpty)
        }
    }

    @Test("a selected mirror refuses a local formula install that has no operation to admit")
    func selectedMirrorRefusesLocalFormulaInstall() async throws {
        let target = reference(.formula, "homebrew/core/wget")
        let policy = try await makePolicyContext(formulae: rules(admission: .open), casks: rules(admission: .open))
        let before = try authoritativeState([])
        let executor = MirrorEnvironmentRecordingExecutor()
        // The production pieces the containment executor composes: the
        // durable-state guard over the Darwin store, holding a selected
        // assignment the daemon retained.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("brewmdm-mirror-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DarwinHomebrewMirrorAssignmentStore(directory: directory.path)
        try store.save(HomebrewMirrorAssignmentRecord(
            highestRevisions: ["00112233-4455-6677-8899-aabbccddeeff": 42],
            assignment: Data("retained-assignment".utf8)
        ))
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: .init(operation: .install, target: target, references: [target])),
            stateCollector: StateCollector(states: [before, before, before, before]),
            executor: executor,
            reportSink: ReportSink(),
            mirrorAdmission: HomebrewMirrorLocalGuard(store: store),
            brewEnvironmentFiles: NoHomebrewBrewEnvironmentFiles()
        )

        let result = try await coordinator.execute(
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000286")!,
            operation: .install,
            target: target
        )

        #expect(result.outcome == .targetDenied)
        #expect(await executor.environments.isEmpty)
        #expect(await executor.plainCalls == 0)
    }

    @Test("legacy executor is invoked but cannot claim launch-bound evidence")
    func legacyExecutorIsInvokedButCannotClaimLaunchBoundEvidence() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open), casks: rules(admission: .open)
        )
        let state = try authoritativeState([stateEntry(target, marker: 0x31, isOutdatedGreedy: true)])
        let executor = NonLaunchBoundCapturingExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy, policy, policy, policy]),
            predictor: PlanPredictor(plan: .init(operation: .upgrade, target: target, references: [target])),
            stateCollector: StateCollector(states: [state, state, state, state, state, state, state]),
            executor: executor,
            greedyCaskArtifactObserver: AvailableGreedyCaskArtifactObserver(),
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            remoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000222",
                target: target, policy: policy, caskUpgradePolicy: .includeSelfUpdating
            ),
            committer: RecordingRemoteCommitter()
        )

        #expect(result.outcome == .containmentUnknown)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .unavailable)
        #expect(await executor.captureCalls == 1)
    }

    @Test("remote greedy-only cask upgrade rejects a removed target")
    func remoteGreedyOnlyCaskUpgradeRejectsRemovedTarget() async throws {
        let target = reference(.cask, "homebrew/cask/latest")
        let policy = try await makePolicyContext(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )
        let before = try authoritativeState([
            stateEntry(target, marker: 0x32, isOutdated: false, isOutdatedGreedy: true),
        ])
        let executor = ChangedWitnessExecutor()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: PolicyProvider(contexts: [policy, policy, policy]),
            predictor: PlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: StateCollector(states: [before, before, before, before, try authoritativeState([])]),
            executor: executor,
            greedyCaskArtifactObserver: AvailableGreedyCaskArtifactObserver(),
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .changed)
        #expect(await executor.launchBoundCalls == 1)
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            ),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: RetainFailingReportLatch(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
            reportLatch: fixture.latch(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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
        let report = try #require(result.report)
        #expect(try fixture.latch().pendingRecord() == .init(
            report: report, origin: .remote(operationID: operation.operationID)
        ))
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
            reportSink: ReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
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

    private func verifiedMirrorAdmission(
        for operation: HomebrewContainmentRemoteOperation,
        clock: MirrorGrantFixtureClock = MirrorGrantFixtureClock()
    ) async throws -> HomebrewVerifiedMirrorAdmission {
        try await MirrorGrantFixture.verified(
            assignment: MirrorBoundaryFixture.assignment(), request: HomebrewMirrorAdmissionRequest(
                operationID: operation.operationID.uuidString.lowercased(),
                deliveryAttemptID: operation.deliveryAttemptID.uuidString.lowercased(),
                offerDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(operation.canonicalOfferDigest),
                operation: .install, target: operation.target
            ), store: MirrorGrantFixtureStore(), clock: clock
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
            reportLatch: latch,
            mirrorAdmission: NoHomebrewMirrorAdmission()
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

private struct TrustedTapFixture {
    let coordinator: HomebrewContainmentCoordinator
    let launcher: RecordingCoordinatorTapLauncher
    let executor: FixedExecutor
}

private actor RecordingCoordinatorTapLauncher: TapOperationLaunching {
    private(set) var launches: [[String]] = []

    func launch(arguments: [String], environment _: [String: String]) throws {
        launches.append(arguments)
    }
}

/// Refuses, as a Homebrew dry run does, until the tap has been added.
private actor TapGatedPlanPredictor: HomebrewDependencyPlanPredicting {
    private let plan: HomebrewDependencyPlanV2
    private let launcher: RecordingCoordinatorTapLauncher

    init(plan: HomebrewDependencyPlanV2, launcher: RecordingCoordinatorTapLauncher) {
        self.plan = plan
        self.launcher = launcher
    }

    func predict(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2 {
        let launches = await launcher.launches
        guard !launches.isEmpty else { throw TestBoundaryError.unavailable }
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
    private(set) var lastCollectedState: HomebrewAuthoritativePackageState?

    init(states: [HomebrewAuthoritativePackageState]) {
        remainingStates = states
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        collectionCount += 1
        guard !remainingStates.isEmpty else { throw TestBoundaryError.exhausted }
        let state = remainingStates.removeFirst()
        lastCollectedState = state
        return state
    }
}

private actor BundleMutatingPolicyProvider: HomebrewPolicyEnforcementContextProviding {
    private let context: PolicyEnforcementContext
    private let file: URL
    private let mutateOnRequest: Int
    private var requests = 0

    init(context: PolicyEnforcementContext, file: URL, mutateOnRequest: Int) {
        self.context = context
        self.file = file
        self.mutateOnRequest = mutateOnRequest
    }

    func enforcementContext() throws -> PolicyEnforcementContext {
        requests += 1
        if requests == mutateOnRequest {
            try Data("changed-before-launch".utf8).write(to: file, options: .atomic)
        }
        return context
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

private final class GreedyCaskFilesystemFixture: @unchecked Sendable {
    let root: URL
    let appBundle: URL
    let executable: URL

    init(cask: String) throws {
        // Exercise the physical spelling even when the checkout is outside /private.
        root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appendingPathComponent("brewmdm-greedy-cask-K-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let caskroom = root.appendingPathComponent("Caskroom/\(cask)", isDirectory: true)
        let metadata = caskroom.appendingPathComponent(".metadata", isDirectory: true)
        appBundle = root.appendingPathComponent("Applications/Example.app", isDirectory: true)
        executable = appBundle.appendingPathComponent("Contents/MacOS/example")
        try FileManager.default.createDirectory(
            at: appBundle.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data("before".utf8).write(to: executable, options: .atomic)
        try Data("""
        {"source":{"tap":"homebrew/cask","version":"latest"},
        "uninstall_artifacts":[{"app":["Example.app"]},
        {"command_wrapper":["example",{"executable":"\(executable.path)"}]},
        {"zap":[{"trash":"~/Library/Example"}]}]}
        """.utf8).write(
            to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"), options: .atomic
        )
        try Data("""
        {"explicit":{"appdir":"\(root.appendingPathComponent("Applications").path)"}}
        """.utf8).write(
            to: metadata.appendingPathComponent("config.json"), options: .atomic
        )
        let latest = caskroom.appendingPathComponent("latest", isDirectory: true)
        try FileManager.default.createDirectory(at: latest, withIntermediateDirectories: true)
        guard symlink(
            appBundle.path,
            latest.appendingPathComponent("Example.app").path
        ) == 0 else { throw TestBoundaryError.unavailable }
    }

    private var displacedPaths: [URL] = []

    func remove() {
        try? FileManager.default.removeItem(at: root)
        for path in displacedPaths { try? FileManager.default.removeItem(at: path) }
    }

    func writeReceipt(_ receipt: String) throws {
        try Data(receipt.utf8).write(
            to: root.appendingPathComponent("Caskroom/latest/.metadata/INSTALL_RECEIPT.json"),
            options: .atomic
        )
    }

    func addAdditionalCaskroomVersion(_ version: String) throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Caskroom/latest/\(version)", isDirectory: true),
            withIntermediateDirectories: false
        )
    }

    func addUnsupportedTraversalEntry() throws {
        let entry = appBundle.appendingPathComponent("Contents/MacOS/unsupported")
        guard mkfifo(entry.path, S_IRUSR | S_IWUSR) == 0 else {
            throw TestBoundaryError.unavailable
        }
    }

    func replaceRootPath() throws {
        let displaced = root.deletingLastPathComponent()
            .appendingPathComponent(root.lastPathComponent + "-displaced", isDirectory: true)
        try FileManager.default.moveItem(at: root, to: displaced)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        displacedPaths.append(displaced)
    }

    func replaceCaskroomPath() throws {
        let caskroom = root.appendingPathComponent("Caskroom", isDirectory: true)
        let displaced = root.appendingPathComponent("Caskroom-displaced", isDirectory: true)
        try FileManager.default.moveItem(at: caskroom, to: displaced)
        try FileManager.default.createDirectory(at: caskroom, withIntermediateDirectories: false)
        displacedPaths.append(displaced)
    }

    func replaceMetadataPath() throws {
        let metadata = root.appendingPathComponent("Caskroom/latest/.metadata", isDirectory: true)
        let displaced = root.appendingPathComponent("Caskroom/latest/.metadata-displaced", isDirectory: true)
        try FileManager.default.moveItem(at: metadata, to: displaced)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        displacedPaths.append(displaced)
    }

    var frameworkPython: URL {
        appBundle.appendingPathComponent("Contents/Frameworks/Python.framework/Versions/3.14/Python")
    }

    func addSupportedInternalLinks() throws {
        let quickContents = appBundle.appendingPathComponent("Contents/Quick.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: quickContents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appBundle.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: frameworkPython.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: frameworkPython.deletingLastPathComponent().appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try Data("python".utf8).write(to: frameworkPython, options: .atomic)
        try addLink("Contents/Quick.app/Contents/Resources", target: "../../Resources")
        try addLink("Contents/Quick.app/Contents/MacOS/example", target: "../../../MacOS/example")
        try addLink("Contents/Frameworks/Python.framework/Versions/Current", target: "3.14")
        try addLink("Contents/Frameworks/Python.framework/Resources", target: "Versions/Current/Resources")
        try addLink("Contents/Frameworks/Python.framework/Python", target: "Versions/Current/Python")
    }

    func addLink(_ relative: String, target: String) throws {
        let path = appBundle.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard symlink(target, path.path) == 0 else { throw TestBoundaryError.unavailable }
    }

    func retargetLink(_ relative: String, to target: String) throws {
        let path = appBundle.appendingPathComponent(relative)
        try FileManager.default.removeItem(at: path)
        guard symlink(target, path.path) == 0 else { throw TestBoundaryError.unavailable }
    }

    func addLinkChain(_ count: Int) throws {
        for index in 0 ..< count {
            let next = index + 1 < count ? "chain-\(index + 1)" : "example"
            try addLink("Contents/MacOS/chain-\(index)", target: next)
        }
    }

    func addInternalBundleLink() throws {
        try FileManager.default.createSymbolicLink(
            at: appBundle.appendingPathComponent("Contents/MacOS/internal"),
            withDestinationURL: executable
        )
    }

    func replaceInternalBundleLinkWithEscape() throws {
        let link = appBundle.appendingPathComponent("Contents/MacOS/internal")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: root.appendingPathComponent("outside")
        )
    }

    func rewriteConfig() throws {
        try Data(#"{"explicit":{"appdir":"/Applications"}}"#.utf8).write(
            to: root.appendingPathComponent("Caskroom/latest/.metadata/config.json"),
            options: .atomic
        )
    }

    func writeReceiptWithWrapper(_ wrapper: [Any]) throws {
        let receipt: [String: Any] = [
            "source": ["tap": "homebrew/cask", "version": "latest"],
            "uninstall_artifacts": [
                ["app": ["Example.app"]],
                ["command_wrapper": wrapper],
                ["zap": [["trash": "~/Library/Example"]]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: receipt).write(
            to: root.appendingPathComponent("Caskroom/latest/.metadata/INSTALL_RECEIPT.json"),
            options: .atomic
        )
    }

    func mutateCaskDirectoryInPlace() throws {
        try Data("generation".utf8).write(
            to: root.appendingPathComponent("Caskroom/latest/generation"),
            options: .atomic
        )
    }

    func replaceStagingLink() throws {
        let link = root.appendingPathComponent("Caskroom/latest/latest/Example.app")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: root.appendingPathComponent("Applications/Other.app")
        )
    }

    func replaceStagingLink(with target: String) throws {
        let link = root.appendingPathComponent("Caskroom/latest/latest/Example.app")
        try FileManager.default.removeItem(at: link)
        guard symlink(target, link.path) == 0 else { throw TestBoundaryError.unavailable }
    }

    func pointCaskroomLink(at destination: URL) throws {
        let link = root.appendingPathComponent("Caskroom/latest/latest/Example.app")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
    }

    func addEscapingBundleLink() throws {
        let outside = root.appendingPathComponent("outside")
        try Data("outside".utf8).write(to: outside, options: .atomic)
        try FileManager.default.createSymbolicLink(
            at: appBundle.appendingPathComponent("Contents/MacOS/escaping"),
            withDestinationURL: outside
        )
    }

    func replaceContentsWithExternalLink() throws {
        let contents = appBundle.appendingPathComponent("Contents", isDirectory: true)
        let external = root.appendingPathComponent("external-contents", isDirectory: true)
        try FileManager.default.moveItem(at: contents, to: external)
        try FileManager.default.createSymbolicLink(at: contents, withDestinationURL: external)
    }

    func addRegularFiles(count: Int) throws {
        let directory = appBundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in 0 ..< count {
            try Data().write(to: directory.appendingPathComponent("entry-\(index)"), options: .atomic)
        }
    }

    func addNestedDirectories(componentLength: Int, depth: Int) throws {
        var directory = appBundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in 0 ..< depth {
            directory.appendPathComponent(
                String(format: "%0*d", componentLength, index), isDirectory: true
            )
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
    }

    func overwriteSameLengthExecutable(with data: Data) throws {
        guard data.count == (try Data(contentsOf: executable)).count else {
            throw TestBoundaryError.unavailable
        }
        let handle = try FileHandle(forWritingTo: executable)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    func inode(of file: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw TestBoundaryError.unavailable }
        return UInt64(info.st_ino)
    }

    func writeOversizedReceipt() throws {
        try Data(repeating: 0x20, count: 1 * 1_024 * 1_024 + 1).write(
            to: root.appendingPathComponent("Caskroom/latest/.metadata/INSTALL_RECEIPT.json"),
            options: .atomic
        )
    }

    func writeOrderedFiles(_ names: [String]) throws {
        let directory = appBundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in names {
            try Data(name.utf8).write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool { lock.withLock { storage } }
    func set() { lock.withLock { storage = true } }
}

private struct FixedManagedConfiguration: HomebrewManagedConfigurationReading {
    let environment: [String: String]
    func managedEnvironment() throws -> [String: String] { environment }
}

private struct FixedBrewEnvironmentFiles: HomebrewBrewEnvironmentFileChecking {
    let result: HomebrewMirrorBrewEnvironment.Refusal?
    func refusal(managedEnvironment _: [String: String]) -> HomebrewMirrorBrewEnvironment.Refusal? { result }
}

private struct FixedEndpointSecrets: HomebrewEndpointSecretProviding {
    let context: HomebrewEndpointSecretContext
    func stage(for _: HomebrewContainmentRemoteOperation) async throws -> HomebrewEndpointSecretContext { context }
}

private actor RecordingMirrorAdmission: HomebrewMirrorAdmitting {
    private let decision: HomebrewMirrorAdmissionDecision
    private let localPermitted: Bool
    private let boundary: HomebrewNetworkBoundary
    private(set) var requests: [HomebrewMirrorAdmissionRequest] = []
    /// The `converging` argument of each boundary request, in order.
    private(set) var boundaryRequests: [Bool] = []

    init(
        decision: HomebrewMirrorAdmissionDecision,
        localPermitted: Bool = true,
        networkBoundary: HomebrewNetworkBoundary = .publicDefault
    ) {
        self.decision = decision
        self.localPermitted = localPermitted
        boundary = networkBoundary
    }

    func networkBoundary(converging: Bool) -> HomebrewNetworkBoundary {
        boundaryRequests.append(converging)
        return boundary
    }

    func admit(_ request: HomebrewMirrorAdmissionRequest) -> HomebrewMirrorAdmissionDecision {
        requests.append(request)
        return decision
    }

    func localOperationPermitted(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) -> Bool { localPermitted }
}

private actor MirrorEnvironmentRecordingExecutor: HomebrewLaunchBoundFixedOperationCapturing {
    private(set) var environments: [[String: String]] = []
    private(set) var plainCalls = 0

    func execute(operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1) { plainCalls += 1 }
    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?
    ) { plainCalls += 1 }

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) -> HomebrewOperationOutputCapture { successfulCapture() }

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?,
        secretContext: HomebrewEndpointSecretContext,
        launchObservation _: HomebrewGreedyCaskArtifactLaunchObservationRequest?
    ) -> HomebrewFixedOperationCaptureResult {
        environments.append(secretContext.environment)
        return .init(capture: successfulCapture(), greedyCaskArtifactWitness: .notRequired)
    }
}

private actor ChangedWitnessExecutor: HomebrewLaunchBoundFixedOperationCapturing {
    private(set) var launchBoundCalls = 0

    func execute(operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1) {}
    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?
    ) {}

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) -> HomebrewOperationOutputCapture { successfulCapture() }

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?,
        secretContext _: HomebrewEndpointSecretContext,
        launchObservation _: HomebrewGreedyCaskArtifactLaunchObservationRequest?
    ) -> HomebrewFixedOperationCaptureResult {
        launchBoundCalls += 1
        return .init(
            capture: successfulCapture(),
            greedyCaskArtifactWitness: .changed(
                preSHA256: Data(repeating: 0x41, count: 32),
                postSHA256: Data(repeating: 0x42, count: 32)
            )
        )
    }
}

private actor UnchangedWitnessExecutor: HomebrewLaunchBoundFixedOperationCapturing {
    private(set) var launchBoundCalls = 0

    func execute(operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1) {}
    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?
    ) {}

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) -> HomebrewOperationOutputCapture { successfulCapture() }

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?,
        secretContext _: HomebrewEndpointSecretContext,
        launchObservation _: HomebrewGreedyCaskArtifactLaunchObservationRequest?
    ) -> HomebrewFixedOperationCaptureResult {
        launchBoundCalls += 1
        return .init(
            capture: successfulCapture(),
            greedyCaskArtifactWitness: .unchanged(sha256: Data(repeating: 0x41, count: 32))
        )
    }
}

private actor NonLaunchBoundCapturingExecutor: HomebrewFixedOperationOutputCapturing {
    private(set) var captureCalls = 0

    func execute(operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1) {}
    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) -> HomebrewOperationOutputCapture {
        captureCalls += 1
        return successfulCapture()
    }

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?,
        secretContext _: HomebrewEndpointSecretContext
    ) -> HomebrewOperationOutputCapture {
        captureCalls += 1
        return successfulCapture()
    }
}

private struct AvailableGreedyCaskArtifactObserver: HomebrewGreedyCaskArtifactObserving {
    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        .available(Data(repeating: 0x41, count: 32))
    }
}

private struct UnavailableGreedyCaskArtifactObserver: HomebrewGreedyCaskArtifactObserving {
    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        .unavailable
    }
}

private final class RecordingGreedyCaskArtifactDiagnosticEmitter: @unchecked Sendable,
    HomebrewGreedyCaskArtifactDiagnosticEmitting
{
    private(set) var statuses: [HomebrewGreedyCaskArtifactNativeDiagnostic.Status] = []

    func emit(_ diagnostic: HomebrewGreedyCaskArtifactNativeDiagnostic) {
        statuses.append(diagnostic.status)
    }
}

private final class ChangedGreedyCaskArtifactObserver: @unchecked Sendable,
    HomebrewGreedyCaskArtifactObserving
{
    private var remaining = [
        HomebrewGreedyCaskArtifactObservation.available(Data(repeating: 0x41, count: 32)),
        .available(Data(repeating: 0x42, count: 32)),
    ]

    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        remaining.removeFirst()
    }
}

private actor FileMutatingExecutor: HomebrewFixedOperationOutputCapturing {
    private let file: URL

    init(file: URL) {
        self.file = file
    }

    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) throws {
        try Data("after".utf8).write(to: file, options: .atomic)
    }

    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?
    ) throws {
        try Data("after".utf8).write(to: file, options: .atomic)
    }

    func executeCapturing(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async -> HomebrewOperationOutputCapture {
        do {
            try execute(operation: operation, target: target)
            return successfulCapture()
        } catch {
            return failedCapture()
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

private actor MirrorWithdrawalTransport: HomebrewMirrorAdmissionTransporting {
    private var initialAssignment: Data?

    init(initialAssignment: Data? = nil) { self.initialAssignment = initialAssignment }

    func fetchMirrorAssignment() -> HomebrewMirrorAssignmentFetch {
        guard let raw = initialAssignment else { return .none }
        initialAssignment = nil
        return .assignment(raw)
    }

    func sendMirrorAssignmentReceipt(_: Data) {}

    func sendMirrorEffectiveReport(_ body: Data) throws {
        let report = try HomebrewMirrorAssignmentProtocolV1.decodeEffectiveReport(body)
        if report.effectiveState == .cleared { throw TestBoundaryError.unavailable }
    }

    func requestMirrorArtefactOffer(_: Data) throws -> HomebrewMirrorOfferAnswer {
        Issue.record("withdrawn assignment must not request an artefact offer")
        throw TestBoundaryError.unavailable
    }

    func requestMirrorArtefactAdmission(_: Data) throws -> HomebrewMirrorAdmissionAnswer {
        Issue.record("withdrawn assignment must not request admission")
        throw TestBoundaryError.unavailable
    }
}

private actor MirrorAssignmentChangeTransport: HomebrewMirrorAdmissionTransporting {
    private var first: Data?
    private let selected: Data
    private let formulaName: String
    private var offeredBytes: Data?

    init(first: Data, selected: Data, formulaName: String) {
        self.first = first
        self.selected = selected
        self.formulaName = formulaName
    }

    func fetchMirrorAssignment() -> HomebrewMirrorAssignmentFetch {
        defer { first = nil }
        return .assignment(first ?? selected)
    }

    func sendMirrorAssignmentReceipt(_: Data) {}
    func sendMirrorEffectiveReport(_: Data) {}

    func requestMirrorArtefactOffer(_ body: Data) throws -> HomebrewMirrorOfferAnswer {
        let request = try HomebrewMirrorArtefactAdmissionProtocolV1.decodeOfferRequest(body)
        let assignment = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(selected)
        let sha = String(repeating: "a", count: 64)
        let bytes = try HomebrewMirrorArtefactAdmissionProtocolV1.encode(HomebrewMirrorArtefactAdmissionV1(
            schemaId: HomebrewMirrorArtefactAdmissionV1Schema.admissionID,
            protocolVersion: HomebrewMirrorArtefactAdmissionLimitsV1.protocolVersion,
            operationId: request.operationId,
            deliveryAttemptId: request.deliveryAttemptId,
            offerDigest: request.offerDigest,
            materialisationJobId: "018f3f66-2bd9-7b70-8000-000000000601",
            materialisationJobDigest: "E2Stb-2Wax_Bns6u3iRSNwatmKOUH0DAgE1pbFUEzrY",
            assignmentId: assignment.assignmentId,
            assignmentRevision: assignment.assignmentRevision,
            assignmentDigest: HomebrewMirrorAssignmentProtocolV1.assignmentDigest(selected),
            materialisationPlanId: assignment.materialisationPlanId,
            materialisationPlanDigest: assignment.materialisationPlanDigest,
            formulaName: formulaName,
            bottleTag: request.bottleTag,
            artefactSha256: sha,
            mirrorUrl: assignment.configuration.artifactBaseURL + "/" + formulaName + "/blobs/sha256:" + sha
        ))
        offeredBytes = bytes
        return .offer(bytes)
    }

    func requestMirrorArtefactAdmission(_ body: Data) throws -> HomebrewMirrorAdmissionAnswer {
        guard body == offeredBytes else { return .refused }
        let instance = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(selected).instanceId
        return .grant(try MirrorGrantFixture.signed(
            offerBytes: body, instanceID: instance, deviceID: "20000000-0000-4000-8000-000000000001"
        ))
    }
}

private struct MirrorRecoveryAuthority: HomebrewContainmentRemoteTargetBindingProviding,
    HomebrewContainmentRemotePolicyRefreshing, HomebrewContainmentRemotePolicyIdentityProviding
{
    let binding: HomebrewContainmentRemoteTargetBinding
    let policy: HomebrewContainmentRemotePolicyIdentity

    func currentTargetBinding() -> HomebrewContainmentRemoteTargetBinding { binding }
    func refresh() {}
    func currentPolicyIdentity() -> HomebrewContainmentRemotePolicyIdentity { policy }
}

private actor RecordingRemoteCommitter: HomebrewContainmentRemoteExecutionCommitting {
    private(set) var startCount = 0
    private(set) var decisionCount = 0
    private(set) var terminalFailures: [HomebrewContainmentRemoteTerminalFailure] = []
    private(set) var prelaunchFailures: [HomebrewContainmentRemotePrelaunchFailure] = []
    private(set) var reportDeliveryCount = 0
    private(set) var capturedTerminations: [String] = []
    private(set) var resultDeliveryCount = 0
    private let onBeginCapture: @Sendable () -> Void

    init(onBeginCapture: @escaping @Sendable () -> Void = {}) { self.onBeginCapture = onBeginCapture }

    func beginOutputCapture() async throws { onBeginCapture() }
    func persistOutputCapture(_ capture: HomebrewOperationOutputCapture) async throws {
        capturedTerminations.append(capture.summary.termination)
    }
    func deliverPendingResult() async throws { resultDeliveryCount += 1 }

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
        let body = #"""
        {"formulae":[
        {"name":"gpl-example","tap":"homebrew/core","full_name":"homebrew/core/gpl-example",
        "desc":null,"homepage":null,"versions":{"stable":"1"},"installed":[],
        "linked_keg":null,"keg_only":false,"pinned":false,"outdated":false,
        "license":"GPL-3.0-only"}],"casks":[]}
        """#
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

    func dependencies(
        forEach formulae: [String],
        observation: HomebrewDependencyObservation
    ) throws -> HomebrewCommandOutput {
        guard formulae == ["homebrew/core/gpl-example"], observation == .declared else {
            throw TestBoundaryError.unavailable
        }
        return HomebrewCommandOutput(stdout: Data("gpl-example: \n".utf8))
    }
}

private func successfulCapture() -> HomebrewOperationOutputCapture {
    HomebrewOperationOutputCapture(
        summary: OperationOutputSummaryV1(stdoutCategories: [], stderrCategories: [], termination: "succeeded"),
        truncated: false, succeeded: true
    )
}

private func failedCapture() -> HomebrewOperationOutputCapture {
    HomebrewOperationOutputCapture(
        summary: OperationOutputSummaryV1(stdoutCategories: [], stderrCategories: [], termination: "io-failed"),
        truncated: false, succeeded: false
    )
}

private func testWitness(
    _ pre: HomebrewGreedyCaskArtifactObservation?,
    _ post: HomebrewGreedyCaskArtifactObservation?
) -> HomebrewGreedyCaskArtifactWitness {
    guard case let .available(preDigest)? = pre,
          case let .available(postDigest)? = post
    else { return .unavailable }
    return preDigest == postDigest ? .unchanged(sha256: preDigest)
        : .changed(preSHA256: preDigest, postSHA256: postDigest)
}

private enum TestBoundaryError: Error {
    case exhausted
    case unavailable
}
