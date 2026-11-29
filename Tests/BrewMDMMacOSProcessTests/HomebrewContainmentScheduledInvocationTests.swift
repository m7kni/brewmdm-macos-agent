import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("scheduled Homebrew containment invocation")
struct HomebrewContainmentScheduledInvocationTests {
    @Test("an unavailable or stale policy fails closed before state collection")
    func unavailablePolicyFailsClosed() async throws {
        let policy = ScheduledPolicyEvaluator(error: .unavailable)
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let operations = ScheduledOperationRunner()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .policyUnavailableOrStale)
        #expect(await collector.callCount == 0)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("a pending report is retried even when no policy operation is needed")
    func pendingReportIsRetriedBeforeEvaluation() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation())
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let operations = ScheduledOperationRunner(pendingFlush: true)
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .reportDeliveryPending)
        #expect(await policy.callCount == 0)
        #expect(await collector.callCount == 0)
        #expect(await operations.flushCount == 1)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("a failed first upload is delivered and cleared by the next scheduled run")
    func retainedLocalReportIsDeliveredByNextScheduledRun() async throws {
        let directory = try ScheduledLatchDirectory()
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/git")
        let policy = ScheduledPolicyProvider(context: try await scheduledPolicyContext())
        let predictor = ScheduledPlanPredictor(plan: HomebrewDependencyPlanV2(
            operation: .install,
            target: target,
            references: [target]
        ))
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let sink = ScheduledReportSink(failures: [true])
        let first = try await HomebrewContainmentCoordinator(
            policyProvider: policy,
            predictor: predictor,
            stateCollector: collector,
            executor: ScheduledFixedExecutor(),
            reportSink: sink,
            reportLatch: directory.latch(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        ).execute(
            executionID: UUID(uuidString: "20000000-0000-4000-8000-000000000101")!,
            operation: .install,
            target: target
        )
        let retained = try #require(first.report)
        #expect(first.reportDeliveryPending)
        #expect(try directory.latch().pendingRecord() == .init(report: retained, origin: .localOrScheduled))

        let gate = directory.gate()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyProvider: policy,
            predictor: predictor,
            stateCollector: collector,
            executor: ScheduledFixedExecutor(),
            reportSink: HomebrewContainmentReportSink { report in
                #expect(throws: HomebrewContainmentCoordinatorError.operationInProgress) {
                    try gate.acquire().release()
                }
                try await sink.submit(report)
            },
            reportLatch: directory.latch(),
            invocationGate: gate,
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let competingLease = try gate.acquire()
        await #expect(throws: HomebrewContainmentCoordinatorError.operationInProgress) {
            try await runner.run()
        }
        competingLease.release()
        #expect(try directory.latch().pendingReport() == retained)
        #expect(await sink.submitted == [retained])

        #expect(try await runner.run() == .contained)
        #expect(try directory.latch().pendingReport() == nil)
        #expect(await sink.submitted == [retained, retained])
    }

    @Test("named and historical remote reports stay pending on the scheduled path",
          arguments: [true, false])
    func retainedRemoteReportStaysPending(named: Bool) async throws {
        let directory = try ScheduledLatchDirectory()
        let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/git")
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x41, count: Int(HomebrewContainmentReportV1Limits.digestBytes))
        )
        let report = HomebrewContainmentReportV1(
            executionId: "20000000-0000-4000-8000-000000000102",
            operation: .install,
            target: target,
            effectiveRevision: 1,
            authenticatedEnvelopeDigest: digest,
            planDigest: digest,
            preStateDigest: digest,
            postStateDigest: nil,
            outcome: .containmentUnknown,
            unexpectedChanges: []
        )
        let executionID = try #require(UUID(uuidString: report.executionId))
        let origin = HomebrewContainmentReportOrigin.remote(operationID: named ? executionID : nil)
        try directory.latch().retain(report, origin: origin)
        let sink = ScheduledReportSink(failures: [])

        let result = try await HomebrewContainmentScheduledInvocationRunner(
            policyProvider: ScheduledPolicyProvider(context: try await scheduledPolicyContext()),
            predictor: ScheduledPlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .install,
                target: target,
                references: [target]
            )),
            stateCollector: ScheduledStateCollector(state: try scheduledState([])),
            executor: ScheduledFixedExecutor(),
            reportSink: sink,
            reportLatch: directory.latch(),
            invocationGate: directory.gate(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        ).run()

        #expect(result == .reportDeliveryPending)
        #expect(try directory.latch().pendingRecord() == .init(report: report, origin: origin))
        #expect(await sink.submitted.isEmpty)
    }

    @Test("a missing required cask fails closed without attempting any mutation")
    func requiredCaskInstallRemainsUnavailable() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation(
            prohibitedFormulae: ["homebrew/core/wget"],
            missingRequiredFormulae: ["homebrew/core/git"],
            missingRequiredCasks: ["homebrew/cask/firefox"]
        ))
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let operations = ScheduledOperationRunner()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .requiredCaskInstallUnavailable)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("reconciliation emits only the closed operation vocabulary in deterministic order")
    func reconciliationUsesOnlyClosedOperations() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation(
            prohibitedFormulae: ["homebrew/core/wget"],
            prohibitedCasks: ["homebrew/cask/firefox"],
            missingRequiredFormulae: ["homebrew/core/git"]
        ))
        let collector = ScheduledStateCollector(state: try scheduledState([
            scheduledEntry(.formula, "homebrew/core/wget", marker: 0x11),
            scheduledEntry(.cask, "homebrew/cask/firefox", marker: 0x12),
        ]))
        let operations = ScheduledOperationRunner()
        let executionIDs = ScheduledExecutionIDs()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate(),
            executionID: { await executionIDs.next() }
        )

        let result = try await runner.run()

        #expect(result == .contained)
        #expect(await operations.recordedOperations == [
            ScheduledOperation(
                operation: .uninstall,
                target: HomebrewPackageReferenceV1(
                    kind: .cask,
                    identity: "homebrew/cask/firefox"
                )
            ),
            ScheduledOperation(
                operation: .uninstall,
                target: HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: "homebrew/core/wget"
                )
            ),
            ScheduledOperation(
                operation: .install,
                target: HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: "homebrew/core/git"
                )
            ),
        ])
    }

    @Test("the first closed operation result stops the cycle")
    func closedOperationStopsCycle() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation(
            prohibitedFormulae: ["homebrew/core/wget"],
            missingRequiredFormulae: ["homebrew/core/git"]
        ))
        let operations = ScheduledOperationRunner(
            results: [HomebrewContainmentExecutionResult(
                outcome: .executionFailedContained,
                report: nil
            )]
        )
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: ScheduledStateCollector(state: try scheduledState([])),
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .operationFailedClosed)
        #expect(await operations.recordedOperations.count == 1)
    }

    @Test("state collection failure fails closed with no scheduled operation")
    func stateCollectionFailureFailsClosed() async throws {
        let collector = ScheduledStateCollector(error: .unavailable)
        let operations = ScheduledOperationRunner()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: ScheduledPolicyEvaluator(result: scheduledEvaluation()),
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledInvocationGate()
        )

        let result = try await runner.run()

        #expect(result == .stateUnavailable)
        #expect(await collector.callCount == 1)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("a refusing invocation gate invokes no downstream scheduled work")
    func refusingInvocationGateStopsBeforeDownstreamWork() async throws {
        let policy = ScheduledPolicyEvaluator(result: scheduledEvaluation())
        let collector = ScheduledStateCollector(state: try scheduledState([]))
        let operations = ScheduledOperationRunner()
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: ScheduledRefusingInvocationGate()
        )

        await #expect(throws: ScheduledTestError.unavailable) {
            _ = try await runner.run()
        }

        #expect(await policy.callCount == 0)
        #expect(await collector.callCount == 0)
        #expect(await operations.flushCount == 0)
        #expect(await operations.recordedOperations.isEmpty)
    }

    @Test("scheduled presentation is fixed and closed")
    func presentationIsFixedAndClosed() {
        #expect(HomebrewContainmentScheduledPresentation(
            result: .contained
        ).standardOutput == "scheduled-contained\n")
        #expect(HomebrewContainmentScheduledPresentation(
            result: .contained
        ).exitStatus == 0)

        for result in HomebrewContainmentScheduledResult.allFailureCases {
            let presentation = HomebrewContainmentScheduledPresentation(result: result)
            #expect(
                presentation.standardOutput
                    == "scheduled-failed-closed: \(result.rawValue)\n"
            )
            #expect(presentation.exitStatus == 0)
        }
    }
}

private enum ScheduledTestError: Error {
    case unavailable
}

private actor ScheduledPolicyEvaluator: HomebrewContainmentScheduledPolicyEvaluating {
    private let result: PolicyEvaluationResultV2?
    private let error: ScheduledTestError?
    private(set) var callCount = 0

    init(result: PolicyEvaluationResultV2) {
        self.result = result
        error = nil
    }

    init(error: ScheduledTestError) {
        result = nil
        self.error = error
    }

    func prepare() throws {
        if let error { throw error }
    }

    func evaluate(
        formulae: [String],
        casks: [String]
    ) throws -> PolicyEvaluationResultV2 {
        callCount += 1
        if let error { throw error }
        return result!
    }
}

private actor ScheduledStateCollector: HomebrewAuthoritativeStateCollecting {
    private let state: HomebrewAuthoritativePackageState?
    private let error: ScheduledTestError?
    private(set) var callCount = 0

    init(state: HomebrewAuthoritativePackageState) {
        self.state = state
        error = nil
    }

    init(error: ScheduledTestError) {
        state = nil
        self.error = error
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        callCount += 1
        if let error { throw error }
        return state!
    }
}

private struct ScheduledOperation: Equatable, Sendable {
    let operation: HomebrewContainmentOperation
    let target: HomebrewPackageReferenceV1
}

private actor ScheduledOperationRunner: HomebrewContainmentScheduledOperationRunning {
    private let pendingFlush: Bool
    private var results: [HomebrewContainmentExecutionResult]
    private(set) var flushCount = 0
    private(set) var recordedOperations: [ScheduledOperation] = []

    init(
        pendingFlush: Bool = false,
        results: [HomebrewContainmentExecutionResult] = []
    ) {
        self.pendingFlush = pendingFlush
        self.results = results
    }

    func flushPendingReport() -> HomebrewContainmentExecutionResult? {
        flushCount += 1
        guard pendingFlush else { return nil }
        return HomebrewContainmentExecutionResult(
            outcome: .containmentUnknown,
            report: nil,
            reportDeliveryPending: true
        )
    }

    func executeScheduled(
        executionID: UUID,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) -> HomebrewContainmentExecutionResult {
        recordedOperations.append(ScheduledOperation(operation: operation, target: target))
        if !results.isEmpty { return results.removeFirst() }
        return HomebrewContainmentExecutionResult(outcome: .executedContained, report: nil)
    }
}

private struct ScheduledPolicyProvider: HomebrewPolicyEnforcementContextProviding {
    let context: PolicyEnforcementContext

    func enforcementContext() -> PolicyEnforcementContext { context }
}

private struct ScheduledPlanPredictor: HomebrewDependencyPlanPredicting {
    let plan: HomebrewDependencyPlanV2

    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) -> HomebrewDependencyPlanV2 { plan }
}

private struct ScheduledFixedExecutor: HomebrewFixedOperationExecuting {
    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) {}

    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
    ) {}
}

private actor ScheduledReportSink: HomebrewContainmentReportSinking {
    private var failures: [Bool]
    private(set) var submitted: [HomebrewContainmentReportV1] = []

    init(failures: [Bool]) {
        self.failures = failures
    }

    func submit(_ report: HomebrewContainmentReportV1) throws {
        submitted.append(report)
        if !failures.isEmpty, failures.removeFirst() {
            throw ScheduledTestError.unavailable
        }
    }
}

private final class ScheduledLatchDirectory: @unchecked Sendable {
    let path: String

    init() throws {
        path = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(
                path: "brewmdm-scheduled-latch-\(UUID().uuidString)",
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
            throw ScheduledTestError.unavailable
        }
    }

    func latch() -> DarwinHomebrewContainmentReportLatch {
        DarwinHomebrewContainmentReportLatch(
            testDirectory: path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    func gate() -> DarwinHomebrewContainmentInvocationGate {
        DarwinHomebrewContainmentInvocationGate(
            testDirectory: path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private actor ScheduledPolicyStore: PolicyTrustStore {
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

private func scheduledPolicyContext() async throws -> PolicyEnforcementContext {
    let openRules = EffectivePolicyRulesV2(
        admission: .open,
        allowed: [],
        required: [],
        prohibited: []
    )
    let payload = EffectivePolicyPayloadV2(
        formulae: openRules,
        casks: openRules,
        forbiddenLicences: nil,
        allowedTaps: nil
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    let privateKey = P256.Signing.PrivateKey()
    let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
        privateKey.publicKey.x963Representation
    )
    let pinnedTrust = PolicyPinnedTrustV2(
        instanceId: "20000000-0000-4000-8000-000000000002",
        deviceId: "30000000-0000-4000-8000-000000000003",
        policyKeyEpoch: 7,
        policyRootPublicKey: publicKey,
        policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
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
        store: ScheduledPolicyStore(record: .valid(state))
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

private struct ScheduledInvocationGate: HomebrewContainmentInvocationGating {
    func acquire() -> any HomebrewContainmentInvocationLease {
        ScheduledInvocationLease()
    }
}

private struct ScheduledRefusingInvocationGate: HomebrewContainmentInvocationGating {
    func acquire() throws -> any HomebrewContainmentInvocationLease {
        throw ScheduledTestError.unavailable
    }
}

private final class ScheduledInvocationLease:
    HomebrewContainmentInvocationLease, @unchecked Sendable
{
    func release() {}
}

private actor ScheduledExecutionIDs {
    private var ordinal: UInt32 = 1

    func next() -> UUID {
        defer { ordinal += 1 }
        return UUID(uuidString: String(
            format: "20000000-0000-4000-8000-%012u",
            ordinal
        ))!
    }
}

private func scheduledEvaluation(
    prohibitedFormulae: [String] = [],
    prohibitedCasks: [String] = [],
    missingRequiredFormulae: [String] = [],
    missingRequiredCasks: [String] = []
) -> PolicyEvaluationResultV2 {
    PolicyEvaluationResultV2(
        prohibitedFormulae: prohibitedFormulae,
        prohibitedCasks: prohibitedCasks,
        missingRequiredFormulae: missingRequiredFormulae,
        missingRequiredCasks: missingRequiredCasks,
        deniedFormulae: [],
        deniedCasks: [],
        localPathInstallDenied: false
    )
}

private func scheduledState(
    _ entries: [HomebrewAuthoritativePackageState.Entry]
) throws -> HomebrewAuthoritativePackageState {
    try HomebrewAuthoritativePackageState(entries: entries)
}

private func scheduledEntry(
    _ kind: HomebrewPackageKindV1,
    _ identity: String,
    marker: UInt8
) -> HomebrewAuthoritativePackageState.Entry {
    HomebrewAuthoritativePackageState.Entry(
        reference: HomebrewPackageReferenceV1(kind: kind, identity: identity),
        contentDigest: Data(repeating: marker, count: 32)
    )
}
