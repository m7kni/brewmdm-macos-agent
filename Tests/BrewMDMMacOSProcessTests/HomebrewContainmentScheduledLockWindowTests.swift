import BrewMDMPolicy
import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

// macos-agent #668: the scheduled check read policy and package state for nine
// to ten seconds while holding the containment lock, so a user's `brew` change
// that started in that window was refused as busy. These tests use the real
// lock file, so a refused probe is the same refusal the user saw.
@Suite("scheduled Homebrew containment lock window")
struct HomebrewContainmentScheduledLockWindowTests {
    @Test("a change with nothing to remediate never holds the lock while it reads policy or state")
    func readOnlyCheckLeavesTheLockFree() async throws {
        let directory = try LockWindowDirectory()
        let gate = directory.gate()
        let policy = LockProbingPolicy(gate: gate)
        let collector = LockProbingCollector(gate: gate)
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: LockWindowOperationRunner(),
            invocationGate: gate
        )

        let result = try await runner.run()

        #expect(result == .contained)
        #expect(await policy.prepareProbes == [true])
        #expect(await collector.probes == [true])
    }

    @Test("a check that finds work takes the lock, reads state again under it and then changes")
    func remediationRereadsStateUnderTheLock() async throws {
        let directory = try LockWindowDirectory()
        let gate = directory.gate()
        let policy = LockProbingPolicy(gate: gate, prohibitedFormulae: ["homebrew/core/wget"])
        let collector = LockProbingCollector(gate: gate)
        let operations = LockWindowOperationRunner(gate: gate)
        let runner = HomebrewContainmentScheduledInvocationRunner(
            policyEvaluator: policy,
            stateCollector: collector,
            operationRunner: operations,
            invocationGate: gate
        )

        let result = try await runner.run()

        #expect(result == .contained)
        // The first read is lock-free; the confirming read and the change are not.
        #expect(await collector.probes == [true, false])
        #expect(await operations.probes == [false])
        #expect(lockIsFree(gate))
    }

    @Test("a local change that waits for the lock runs once a scheduled check releases it")
    func waitingLocalChangeRunsAfterTheLockIsReleased() throws {
        let directory = try LockWindowDirectory()
        let held = try directory.gate().acquire()
        defer { held.release() }
        let local = DarwinHomebrewContainmentInvocationGate(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            waitingUpTo: .seconds(10)
        )

        let started = ContinuousClock.now
        // Release from a real refused probe. A queued timer can be starved
        // while other tests are blocking the dispatch pool.
        let lease = try local.acquire {
            if ContinuousClock.now - started >= .milliseconds(300) { held.release() }
        }
        lease.release()

        #expect(ContinuousClock.now - started >= .milliseconds(250))
        #expect(ContinuousClock.now - started < .seconds(8))
    }

    @Test("a local change still gets the busy refusal when the lock is never released")
    func waitingLocalChangeIsRefusedAfterTheBound() throws {
        let directory = try LockWindowDirectory()
        let held = try directory.gate().acquire()
        defer { held.release() }
        let local = DarwinHomebrewContainmentInvocationGate(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            waitingUpTo: .milliseconds(300)
        )

        let started = ContinuousClock.now
        #expect(throws: HomebrewContainmentCoordinatorError.operationInProgress) {
            try local.acquire()
        }

        #expect(ContinuousClock.now - started >= .milliseconds(250))
        #expect(ContinuousClock.now - started < .seconds(8))
    }

    @Test("the production wait is a short fixed bound and the plain gate does not wait")
    func productionWaitIsBounded() throws {
        #expect(DarwinHomebrewContainmentInvocationGate.localChangeWaitLimit == .seconds(30))
        let directory = try LockWindowDirectory()
        let held = try directory.gate().acquire()
        defer { held.release() }

        let started = ContinuousClock.now
        #expect(throws: HomebrewContainmentCoordinatorError.operationInProgress) {
            try directory.gate().acquire()
        }

        #expect(ContinuousClock.now - started < .seconds(1))
    }
}

private final class LockWindowDirectory: Sendable {
    let path: String

    init() throws {
        path = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(
                path: "brewmdm-lock-window-\(UUID().uuidString)",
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
            throw LockWindowTestError.unavailable
        }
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

private enum LockWindowTestError: Error {
    case unavailable
}

/// Whether a second, independent taker of the lock gets it right now.
private func lockIsFree(_ gate: DarwinHomebrewContainmentInvocationGate) -> Bool {
    do {
        try gate.acquire().release()
        return true
    } catch {
        return false
    }
}

private actor LockProbingPolicy: HomebrewContainmentScheduledPolicyEvaluating {
    private let gate: DarwinHomebrewContainmentInvocationGate
    private let prohibitedFormulae: [String]
    private(set) var prepareProbes: [Bool] = []

    init(gate: DarwinHomebrewContainmentInvocationGate, prohibitedFormulae: [String] = []) {
        self.gate = gate
        self.prohibitedFormulae = prohibitedFormulae
    }

    func prepare() {
        prepareProbes.append(lockIsFree(gate))
    }

    func evaluate(
        formulae: [String],
        casks: [String]
    ) -> PolicyEvaluationResultV2 {
        PolicyEvaluationResultV2(
            prohibitedFormulae: prohibitedFormulae,
            prohibitedCasks: [],
            missingRequiredFormulae: [],
            missingRequiredCasks: [],
            deniedFormulae: [],
            deniedCasks: [],
            localPathInstallDenied: false
        )
    }
}

private actor LockProbingCollector: HomebrewAuthoritativeStateCollecting {
    private let gate: DarwinHomebrewContainmentInvocationGate
    private(set) var probes: [Bool] = []

    init(gate: DarwinHomebrewContainmentInvocationGate) {
        self.gate = gate
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        probes.append(lockIsFree(gate))
        return try HomebrewAuthoritativePackageState(entries: [])
    }
}

private actor LockWindowOperationRunner: HomebrewContainmentScheduledOperationRunning {
    private let gate: DarwinHomebrewContainmentInvocationGate?
    private(set) var probes: [Bool] = []

    init(gate: DarwinHomebrewContainmentInvocationGate? = nil) {
        self.gate = gate
    }
    func flushPendingReport() -> HomebrewContainmentExecutionResult? { nil }

    func executeScheduled(
        executionID: UUID,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) -> HomebrewContainmentExecutionResult {
        if let gate { probes.append(lockIsFree(gate)) }
        return HomebrewContainmentExecutionResult(outcome: .executedContained, report: nil)
    }
}
