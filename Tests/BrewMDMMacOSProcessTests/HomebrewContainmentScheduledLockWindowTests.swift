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
}

private final class LockWindowDirectory: @unchecked Sendable {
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
    private(set) var prepareProbes: [Bool] = []

    init(gate: DarwinHomebrewContainmentInvocationGate) {
        self.gate = gate
    }

    func prepare() {
        prepareProbes.append(lockIsFree(gate))
    }

    func evaluate(
        formulae: [String],
        casks: [String]
    ) -> PolicyEvaluationResultV2 {
        PolicyEvaluationResultV2(
            prohibitedFormulae: [],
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

private struct LockWindowOperationRunner: HomebrewContainmentScheduledOperationRunning {
    func flushPendingReport() -> HomebrewContainmentExecutionResult? { nil }

    func executeScheduled(
        executionID: UUID,
        operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) -> HomebrewContainmentExecutionResult {
        HomebrewContainmentExecutionResult(outcome: .executedContained, report: nil)
    }
}
