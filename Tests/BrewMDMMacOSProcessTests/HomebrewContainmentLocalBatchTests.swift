import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMMacOSProcess

/// macos-agent #440: a signed-in user's forwarded `brew upgrade` and
/// `brew update` run through the containment lease and the verified policy.
@Suite("forwarded local brew upgrade and update")
struct HomebrewContainmentLocalBatchTests {
    @Test("brew upgrade sends every outdated formula through the coordinator, and a denied one does not stop the rest")
    func upgradeAllAttemptsEveryOutdatedFormula() async throws {
        let tool = Self.formula("fixture-tool")
        let denied = Self.formula("fixture-denied")
        let current = Self.formula("fixture-current")
        let app = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/fixture-app")
        let state = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: tool, contentDigest: Self.digest(1), isOutdated: true),
            .init(reference: denied, contentDigest: Self.digest(2), isOutdated: true),
            .init(reference: current, contentDigest: Self.digest(3)),
            .init(reference: app, contentDigest: Self.digest(4), isOutdated: true),
        ])
        let runner = RecordingLocalOperationRunner(outcomes: [denied.identity: .targetDenied])
        let gate = CountingLocalGate()

        let attempts = try await HomebrewContainmentLocalUpgradeAllRunner(
            stateCollector: FixedLocalStateCollector(states: [state]),
            operationRunner: runner,
            invocationGate: gate
        ).run()

        #expect(await runner.calls() == [
            LocalOperationCall(operation: .upgrade, target: denied),
            LocalOperationCall(operation: .upgrade, target: tool),
        ])
        #expect(attempts.attempts.map(\.target) == [denied, tool])
        #expect(gate.acquisitions() == 1)
        #expect(gate.releases() == 1)
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(attempts).outcome == .targetDenied)
    }

    @Test("brew upgrade does not record a formula an earlier step already upgraded as a dependency as denied")
    func upgradeAllSkipsFormulaUpgradedAsDependency() async throws {
        // The batch runs formulae in identity order, so the names sort alphabetically.
        let first = Self.formula("fixture-alpha")
        let dependency = Self.formula("fixture-bravo")
        let last = Self.formula("fixture-charlie")
        let before = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: first, contentDigest: Self.digest(1), isOutdated: true),
            .init(reference: dependency, contentDigest: Self.digest(2), isOutdated: true),
            .init(reference: last, contentDigest: Self.digest(3), isOutdated: true),
        ])
        // The first upgrade brought the dependency to its new version.
        let afterFirst = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: first, contentDigest: Self.digest(4)),
            .init(reference: dependency, contentDigest: Self.digest(5)),
            .init(reference: last, contentDigest: Self.digest(3), isOutdated: true),
        ])
        // The coordinator refuses an upgrade of a formula that is not outdated.
        let runner = RecordingLocalOperationRunner(outcomes: [dependency.identity: .targetDenied])

        let batch = try await HomebrewContainmentLocalUpgradeAllRunner(
            stateCollector: FixedLocalStateCollector(states: [before, afterFirst, afterFirst]),
            operationRunner: runner,
            invocationGate: CountingLocalGate()
        ).run()

        #expect(await runner.calls() == [
            LocalOperationCall(operation: .upgrade, target: first),
            LocalOperationCall(operation: .upgrade, target: last),
        ])
        #expect(batch.attempts.map(\.target) == [first, last])
        #expect(batch.attempts.map(\.result.outcome) == [.executedContained, .executedContained])
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(batch).outcome == .executedContained)
    }

    @Test("brew upgrade still records a policy-prohibited formula as denied after an earlier upgrade")
    func upgradeAllStillDeniesProhibitedFormula() async throws {
        let first = Self.formula("fixture-first")
        let prohibited = Self.formula("fixture-prohibited")
        let before = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: first, contentDigest: Self.digest(1), isOutdated: true),
            .init(reference: prohibited, contentDigest: Self.digest(2), isOutdated: true),
        ])
        // The refused formula was never upgraded, so it is still outdated.
        let afterFirst = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: first, contentDigest: Self.digest(3)),
            .init(reference: prohibited, contentDigest: Self.digest(2), isOutdated: true),
        ])
        let runner = RecordingLocalOperationRunner(outcomes: [prohibited.identity: .targetDenied])

        let batch = try await HomebrewContainmentLocalUpgradeAllRunner(
            stateCollector: FixedLocalStateCollector(states: [before, afterFirst]),
            operationRunner: runner,
            invocationGate: CountingLocalGate()
        ).run()

        #expect(await runner.calls() == [
            LocalOperationCall(operation: .upgrade, target: first),
            LocalOperationCall(operation: .upgrade, target: prohibited),
        ])
        #expect(batch.attempts.map(\.result.outcome) == [.executedContained, .targetDenied])
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(batch).outcome == .targetDenied)
    }

    @Test("stale policy stops the batch without hiding earlier outcomes or reporting a package ban", arguments: [
        HomebrewContainmentOutcomeV1.targetDenied, .executionFailedContained, .executedContained, .executedWithAdmittedDivergence,
    ])
    func stalePolicyAfterEarlierAttempt(_ earlier: HomebrewContainmentOutcomeV1) async throws {
        let first = Self.formula("fixture-first")
        let second = Self.formula("fixture-second")
        let third = Self.formula("fixture-third")
        let state = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: first, contentDigest: Self.digest(1), isOutdated: true),
            .init(reference: second, contentDigest: Self.digest(2), isOutdated: true),
            .init(reference: third, contentDigest: Self.digest(3), isOutdated: true),
        ])
        let runner = RecordingLocalOperationRunner(outcomes: [first.identity: earlier, second.identity: .policyUnavailableOrCorrupt])
        let batch = try await HomebrewContainmentLocalUpgradeAllRunner(
            stateCollector: FixedLocalStateCollector(states: [state]), operationRunner: runner, invocationGate: CountingLocalGate()
        ).run()
        #expect(batch.attempts.map(\.target) == [first, second])
        #expect(batch.attempts.map(\.result.outcome) == [earlier, .policyUnavailableOrCorrupt])
        let aggregate = HomebrewContainmentLocalUpgradeAllRunner.aggregate(batch)
        #expect(aggregate.outcome == .policyUnavailableOrCorrupt)
        #expect(!aggregate.localWritesDenied)
        #expect(HomebrewContainmentCommandPresentation(result: aggregate).standardOutput == "policy-unavailable-or-corrupt\n")
    }

    @Test("brew upgrade with nothing outdated succeeds without a coordinator call")
    func upgradeAllWithNothingOutdatedSucceeds() async throws {
        let state = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: Self.formula("fixture-current"), contentDigest: Self.digest(1)),
        ])
        let runner = RecordingLocalOperationRunner(outcomes: [:])

        let attempts = try await HomebrewContainmentLocalUpgradeAllRunner(
            stateCollector: FixedLocalStateCollector(states: [state]),
            operationRunner: runner,
            invocationGate: CountingLocalGate()
        ).run()

        #expect(attempts.attempts.isEmpty)
        #expect(await runner.calls().isEmpty)
        let aggregate = HomebrewContainmentLocalUpgradeAllRunner.aggregate(attempts)
        #expect(aggregate.outcome == .executedContained)
        #expect(!aggregate.reportDeliveryPending)
    }

    @Test("brew upgrade stops immediately when a containment report is pending delivery")
    func upgradeAllStopsWhenReportDeliveryIsPending() async throws {
        let first = Self.formula("fixture-first")
        let second = Self.formula("fixture-second")
        let state = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: first, contentDigest: Self.digest(1), isOutdated: true),
            .init(reference: second, contentDigest: Self.digest(2), isOutdated: true),
        ])
        let runner = RecordingLocalOperationRunner(
            outcomes: [:],
            pendingIdentities: [first.identity]
        )

        let attempts = try await HomebrewContainmentLocalUpgradeAllRunner(
            stateCollector: FixedLocalStateCollector(states: [state]),
            operationRunner: runner,
            invocationGate: CountingLocalGate()
        ).run()

        #expect(await runner.calls() == [LocalOperationCall(operation: .upgrade, target: first)])
        #expect(attempts.attempts.map(\.target) == [first])
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(attempts).reportDeliveryPending)
    }

    @Test(arguments: [
        HomebrewContainmentOutcomeV1.policyUnavailableOrCorrupt,
        .containmentBreach,
        .containmentUnknown,
    ])
    func upgradeAllStopsOnBlockingOutcome(_ blockingOutcome: HomebrewContainmentOutcomeV1) async throws {
        let first = Self.formula("fixture-first")
        let second = Self.formula("fixture-second")
        let state = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: first, contentDigest: Self.digest(1), isOutdated: true),
            .init(reference: second, contentDigest: Self.digest(2), isOutdated: true),
        ])
        let runner = RecordingLocalOperationRunner(outcomes: [first.identity: blockingOutcome])

        let attempts = try await HomebrewContainmentLocalUpgradeAllRunner(
            stateCollector: FixedLocalStateCollector(states: [state]),
            operationRunner: runner,
            invocationGate: CountingLocalGate()
        ).run()

        #expect(await runner.calls() == [LocalOperationCall(operation: .upgrade, target: first)])
        #expect(attempts.attempts.map(\.target) == [first])
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(attempts).outcome == blockingOutcome)
    }

    @Test("brew update runs native update with the verified deny lists and succeeds")
    func updateSucceedsWithDenyLists() async throws {
        let state = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: Self.formula("fixture-tool"), contentDigest: Self.digest(1)),
        ])
        let deny = try #require(HomebrewLocalUpdateDenyProjection(
            prohibitedFormulae: ["homebrew/core/fixture-denied"], prohibitedCasks: []
        ))
        let updater = RecordingLocalUpdater(succeeds: true)
        let gate = CountingLocalGate()

        let result = try await HomebrewContainmentLocalUpdateRunner(
            policy: { HomebrewLocalUpdatePolicy(deny: deny) { _ in true } },
            stateCollector: FixedLocalStateCollector(states: [state, state]),
            updater: updater,
            invocationGate: gate
        ).run()

        #expect(result.outcome == .executedContained)
        #expect(await updater.denies() == [deny])
        #expect(gate.acquisitions() == 1)
        #expect(gate.releases() == 1)
    }

    @Test("a package that appears during brew update and is not admitted is a containment breach")
    func updateFlagsAnUnadmittedMigration() async throws {
        let tool = Self.formula("fixture-tool")
        let replacement = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/fixture-replacement")
        let before = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: tool, contentDigest: Self.digest(1)),
        ])
        let after = try HomebrewAuthoritativePackageState(entries: [
            .init(reference: replacement, contentDigest: Self.digest(2)),
        ])
        let deny = try #require(HomebrewLocalUpdateDenyProjection(prohibitedFormulae: [], prohibitedCasks: []))
        let checked = CheckedReferences()

        let result = try await HomebrewContainmentLocalUpdateRunner(
            policy: {
                HomebrewLocalUpdatePolicy(deny: deny) { references in
                    checked.record(references)
                    return false
                }
            },
            stateCollector: FixedLocalStateCollector(states: [before, after]),
            updater: RecordingLocalUpdater(succeeds: true),
            invocationGate: CountingLocalGate()
        ).run()

        #expect(result.outcome == .containmentBreach)
        #expect(checked.values() == [[replacement]])
    }

    @Test("brew update waits while a containment report awaits delivery or recovery")
    func updateWaitsForPendingReport() async throws {
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x41, count: Int(HomebrewContainmentReportV1Limits.digestBytes))
        )
        let pending = HomebrewContainmentReportV1(
            executionId: "20000000-0000-4000-8000-000000000102",
            operation: .install,
            target: Self.formula("fixture-tool"),
            effectiveRevision: 1,
            authenticatedEnvelopeDigest: digest,
            planDigest: digest,
            preStateDigest: digest,
            postStateDigest: nil,
            outcome: .containmentUnknown,
            unexpectedChanges: []
        )
        let latch = VolatileHomebrewContainmentReportLatch()
        try latch.retain(pending, origin: .remote(operationID: nil))
        let updater = RecordingLocalUpdater(succeeds: true)
        let deny = try #require(HomebrewLocalUpdateDenyProjection(prohibitedFormulae: [], prohibitedCasks: []))
        let gate = CountingLocalGate()

        let result = try await HomebrewContainmentLocalUpdateRunner(
            policy: { HomebrewLocalUpdatePolicy(deny: deny) { _ in true } },
            stateCollector: FixedLocalStateCollector(states: []),
            updater: updater,
            invocationGate: gate,
            reportLatch: latch
        ).run()

        #expect(result.outcome == .containmentUnknown)
        #expect(result.reportDeliveryPending)
        #expect(result.report == pending)
        #expect(await updater.denies().isEmpty)
        #expect(gate.releases() == 1)
        // The pending report stays for its own delivery or recovery.
        #expect(latch.pendingReport() == pending)
    }

    @Test("brew update without verified policy refuses before running native Homebrew")
    func updateRefusesWithoutPolicy() async throws {
        let updater = RecordingLocalUpdater(succeeds: true)
        let result = try await HomebrewContainmentLocalUpdateRunner(
            policy: { throw HomebrewContainmentCoordinatorError.invalidState },
            stateCollector: FixedLocalStateCollector(states: []),
            updater: updater,
            invocationGate: CountingLocalGate()
        ).run()

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(await updater.denies().isEmpty)
    }

    @Test("a failed native update is reported as a contained failure")
    func failedUpdateIsContainedFailure() async throws {
        let state = try HomebrewAuthoritativePackageState(entries: [])
        let deny = try #require(HomebrewLocalUpdateDenyProjection(prohibitedFormulae: [], prohibitedCasks: []))
        let result = try await HomebrewContainmentLocalUpdateRunner(
            policy: { HomebrewLocalUpdatePolicy(deny: deny) { _ in true } },
            stateCollector: FixedLocalStateCollector(states: [state, state]),
            updater: RecordingLocalUpdater(succeeds: false),
            invocationGate: CountingLocalGate()
        ).run()

        #expect(result.outcome == .executionFailedContained)
    }

    @Test("every package a brew update brings in must pass the verified policy's package admission")
    func updatePolicyUsesPackageAdmission() async throws {
        let openRules = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
        let context = try await localUpdatePolicyContext(payload: EffectivePolicyPayloadV2(
            formulae: openRules,
            casks: EffectivePolicyRulesV2(
                admission: .allowlist,
                allowed: ["homebrew/cask/fixture-allowed"],
                required: [],
                prohibited: []
            ),
            forbiddenPackages: [
                EffectivePolicyEnvelopeV2PackageReference(kind: .formula, identity: "homebrew/core/fixture-forbidden"),
            ],
            allowedTaps: ["homebrew/cask", "homebrew/core"]
        ))
        let policy = try #require(HomebrewLocalUpdatePolicy(context: context))
        let allowedCask = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/fixture-allowed")
        let otherCask = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/fixture-other")
        let untapped = HomebrewPackageReferenceV1(kind: .formula, identity: "fixture-org/tools/fixture-tool")

        #expect(policy.admits([allowedCask, Self.formula("fixture-tool")]))
        // Outside the cask allowlist.
        #expect(!policy.admits([otherCask]))
        // A forbidden package, and a formula from a tap the policy does not allow.
        #expect(!policy.admits([Self.formula("fixture-forbidden")]))
        #expect(!policy.admits([untapped]))
        #expect(!policy.admits([allowedCask, otherCask]))
        // Forbidden packages are also handed to native Homebrew up front.
        #expect(policy.deny.formulae == "fixture-forbidden")
        #expect(policy.deny.casks == "")
    }

    private static func formula(_ token: String) -> HomebrewPackageReferenceV1 {
        HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/\(token)")
    }

    private static func digest(_ marker: UInt8) -> Data {
        Data(repeating: marker, count: 32)
    }
}

private struct LocalOperationCall: Equatable, Sendable {
    let operation: HomebrewContainmentOperation
    let target: HomebrewPackageReferenceV1
}

private actor RecordingLocalOperationRunner: HomebrewContainmentLocalOperationRunning {
    private let outcomes: [String: HomebrewContainmentOutcomeV1]
    private let pendingIdentities: Set<String>
    private var recorded: [LocalOperationCall] = []

    init(
        outcomes: [String: HomebrewContainmentOutcomeV1],
        pendingIdentities: Set<String> = []
    ) {
        self.outcomes = outcomes
        self.pendingIdentities = pendingIdentities
    }

    func refusalBeforeCollectingTargets() -> HomebrewContainmentExecutionResult? { nil }

    func execute(
        executionID _: UUID,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewContainmentExecutionResult {
        recorded.append(LocalOperationCall(operation: operation, target: target))
        return HomebrewContainmentExecutionResult(
            outcome: outcomes[target.identity] ?? .executedContained,
            report: nil,
            reportDeliveryPending: pendingIdentities.contains(target.identity)
        )
    }

    func calls() -> [LocalOperationCall] { recorded }
}

private actor FixedLocalStateCollector: HomebrewAuthoritativeStateCollecting {
    private var states: [HomebrewAuthoritativePackageState]

    init(states: [HomebrewAuthoritativePackageState]) {
        self.states = states
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        guard !states.isEmpty else { throw HomebrewContainmentCoordinatorError.invalidState }
        return states.removeFirst()
    }
}

private actor RecordingLocalUpdater: HomebrewLocalUpdateRunning {
    private let succeeds: Bool
    private var recorded: [HomebrewLocalUpdateDenyProjection] = []

    init(succeeds: Bool) {
        self.succeeds = succeeds
    }

    func runLocalUpdate(deny: HomebrewLocalUpdateDenyProjection, launchGuard _: PolicyLaunchGuard?) async throws {
        recorded.append(deny)
        guard succeeds else { throw MacOSHomebrewProcessError.launchFailed }
    }

    func denies() -> [HomebrewLocalUpdateDenyProjection] { recorded }
}

private final class CountingLocalGate: HomebrewContainmentInvocationGating, Sendable {
    private let counts = Mutex((acquired: 0, released: 0))

    func acquire() throws -> any HomebrewContainmentInvocationLease {
        counts.withLock { $0.acquired += 1 }
        return CountingLocalLease(gate: self)
    }

    func recordRelease() {
        counts.withLock { $0.released += 1 }
    }

    func acquisitions() -> Int { counts.withLock { $0.acquired } }

    func releases() -> Int { counts.withLock { $0.released } }
}

private final class CountingLocalLease: HomebrewContainmentInvocationLease, Sendable {
    private let gate: CountingLocalGate

    init(gate: CountingLocalGate) {
        self.gate = gate
    }

    func release() { gate.recordRelease() }
}

private final class CheckedReferences: Sendable {
    private let recorded = Mutex<[[HomebrewPackageReferenceV1]]>([])

    func record(_ references: [HomebrewPackageReferenceV1]) {
        recorded.withLock { $0.append(references) }
    }

    func values() -> [[HomebrewPackageReferenceV1]] { recorded.withLock { $0 } }
}

private actor LocalUpdatePolicyStore: PolicyTrustStore {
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

/// A verified policy context signed by a throwaway key, as the scheduled
/// invocation tests build one.
private func localUpdatePolicyContext(
    payload: EffectivePolicyPayloadV2
) async throws -> PolicyEnforcementContext {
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
        store: LocalUpdatePolicyStore(record: .valid(state))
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
