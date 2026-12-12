import BrewMDMProtocol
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
        #expect(attempts.map(\.target) == [denied, tool])
        #expect(gate.acquisitions() == 1)
        #expect(gate.releases() == 1)
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(attempts).outcome == .targetDenied)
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

        #expect(attempts.isEmpty)
        #expect(await runner.calls().isEmpty)
        let aggregate = HomebrewContainmentLocalUpgradeAllRunner.aggregate(attempts)
        #expect(aggregate.outcome == .executedContained)
        #expect(!aggregate.reportDeliveryPending)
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

        let outcome = try await HomebrewContainmentLocalUpdateRunner(
            policy: { HomebrewLocalUpdatePolicy(deny: deny) { _ in true } },
            stateCollector: FixedLocalStateCollector(states: [state, state]),
            updater: updater,
            invocationGate: gate
        ).run()

        #expect(outcome == .executedContained)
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

        let outcome = try await HomebrewContainmentLocalUpdateRunner(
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

        #expect(outcome == .containmentBreach)
        #expect(checked.values() == [[replacement]])
    }

    @Test("brew update without verified policy refuses before running native Homebrew")
    func updateRefusesWithoutPolicy() async throws {
        let updater = RecordingLocalUpdater(succeeds: true)
        let outcome = try await HomebrewContainmentLocalUpdateRunner(
            policy: { throw HomebrewContainmentCoordinatorError.invalidState },
            stateCollector: FixedLocalStateCollector(states: []),
            updater: updater,
            invocationGate: CountingLocalGate()
        ).run()

        #expect(outcome == .policyUnavailableOrCorrupt)
        #expect(await updater.denies().isEmpty)
    }

    @Test("a failed native update is reported as a contained failure")
    func failedUpdateIsContainedFailure() async throws {
        let state = try HomebrewAuthoritativePackageState(entries: [])
        let deny = try #require(HomebrewLocalUpdateDenyProjection(prohibitedFormulae: [], prohibitedCasks: []))
        let outcome = try await HomebrewContainmentLocalUpdateRunner(
            policy: { HomebrewLocalUpdatePolicy(deny: deny) { _ in true } },
            stateCollector: FixedLocalStateCollector(states: [state, state]),
            updater: RecordingLocalUpdater(succeeds: false),
            invocationGate: CountingLocalGate()
        ).run()

        #expect(outcome == .executionFailedContained)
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
    private var recorded: [LocalOperationCall] = []

    init(outcomes: [String: HomebrewContainmentOutcomeV1]) {
        self.outcomes = outcomes
    }

    func execute(
        executionID _: UUID,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewContainmentExecutionResult {
        recorded.append(LocalOperationCall(operation: operation, target: target))
        return HomebrewContainmentExecutionResult(
            outcome: outcomes[target.identity] ?? .executedContained,
            report: nil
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

    func runLocalUpdate(deny: HomebrewLocalUpdateDenyProjection) async throws {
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
