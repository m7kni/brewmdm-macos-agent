import BrewMDMPolicy
import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("local Homebrew containment invocation")
struct HomebrewContainmentLocalInvocationTests {
    @Test(arguments: [
        ("install", "formula", HomebrewContainmentOperation.install, HomebrewPackageKindV1.formula),
        ("install", "cask", HomebrewContainmentOperation.install, HomebrewPackageKindV1.cask),
        ("upgrade", "formula", HomebrewContainmentOperation.upgrade, HomebrewPackageKindV1.formula),
        ("uninstall", "formula", HomebrewContainmentOperation.uninstall, HomebrewPackageKindV1.formula),
        ("uninstall", "cask", HomebrewContainmentOperation.uninstall, HomebrewPackageKindV1.cask),
    ])
    func acceptsOnlyTypedOperationsAndKinds(
        operationToken: String,
        kindToken: String,
        operation: HomebrewContainmentOperation,
        kind: HomebrewPackageKindV1
    ) throws {
        let identity = kind == .formula
            ? "homebrew/core/git" : "homebrew/cask/firefox"

        let invocation = try HomebrewContainmentLocalInvocation.parse(
            commandArguments: [operationToken, kindToken, identity]
        )

        #expect(invocation.operation == operation)
        #expect(invocation.target == HomebrewPackageReferenceV1(
            kind: kind,
            identity: identity
        ))
    }

    @Test(arguments: [
        [],
        ["install"],
        ["install", "formula"],
        ["/usr/local/bin/brewmdm-containment", "install", "formula", "homebrew/core/git"],
        ["upgrade", "cask", "homebrew/cask/firefox"],
        ["update", "formula", "homebrew/core/git"],
        ["install", "package", "homebrew/core/git"],
        ["install", "formula", "--force"],
        ["install", "formula", "/tmp/local.rb"],
        ["install", "formula", "Homebrew/core/git"],
    ])
    func rejectsEveryOpenEndedOrNoncanonicalShape(_ arguments: [String]) {
        #expect(throws: HomebrewContainmentLocalInvocationError.invalidInvocation) {
            try HomebrewContainmentLocalInvocation.parse(commandArguments: arguments)
        }
    }

    @Test("runner fails closed before touching operation dependencies when policy is unavailable")
    func runnerFailsClosedWithoutPolicy() async throws {
        let policy = UnavailableLocalPolicyProvider()
        let predictor = UnexpectedLocalPredictor()
        let collector = UnexpectedLocalStateCollector()
        let executor = UnexpectedLocalExecutor()
        let sink = UnexpectedLocalReportSink()
        let runner = HomebrewContainmentLocalInvocationRunner(
            policyProvider: policy,
            predictor: predictor,
            stateCollector: collector,
            executor: executor,
            reportSink: sink,
            invocationGate: PermissiveLocalInvocationGate(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await runner.run(
            commandArguments: ["install", "formula", "homebrew/core/git"],
            executionID: UUID(uuidString: "10000000-0000-4000-8000-000000000011")!
        )

        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(result.report == nil)
        #expect(await policy.requestCount == 1)
        #expect(await predictor.callCount == 0)
        #expect(await collector.callCount == 0)
        #expect(await executor.callCount == 0)
        #expect(await sink.callCount == 0)
    }

    @Test("independent process gates cannot overlap")
    func independentProcessGatesCannotOverlap() throws {
        let fixture = try LocalInvocationGateDirectoryFixture()
        let firstGate = DarwinHomebrewContainmentInvocationGate(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let secondGate = DarwinHomebrewContainmentInvocationGate(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        let firstLease = try firstGate.acquire()
        #expect(throws: HomebrewContainmentCoordinatorError.operationInProgress) {
            try secondGate.acquire()
        }
        firstLease.release()

        let secondLease = try secondGate.acquire()
        secondLease.release()
    }

    @Test("an unsafe pre-existing lock is rejected without mutation")
    func unsafePreexistingLockIsNotMutated() throws {
        let fixture = try LocalInvocationGateDirectoryFixture()
        let unrelatedPath = "\(fixture.path)/unrelated"
        let lockPath = "\(fixture.path)/.homebrew-containment.v1.lock"
        #expect(FileManager.default.createFile(
            atPath: unrelatedPath,
            contents: Data("unrelated\n".utf8)
        ))
        guard chmod(unrelatedPath, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH) == 0,
              link(unrelatedPath, lockPath) == 0
        else {
            throw LocalInvocationTestError.unexpectedCall
        }
        let gate = DarwinHomebrewContainmentInvocationGate(
            testDirectory: fixture.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: HomebrewContainmentCoordinatorError.invalidState) {
            try gate.acquire()
        }

        var status = stat()
        guard lstat(unrelatedPath, &status) == 0 else {
            throw LocalInvocationTestError.unexpectedCall
        }
        #expect(
            status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
                == S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH
        )
        #expect(status.st_nlink == 2)
    }

    @Test(arguments: [
        HomebrewContainmentOutcomeV1.policyUnavailableOrCorrupt,
        .targetDenied,
        .predictionUnavailableOrAmbiguous,
        .predictedMemberDenied,
        .preStateChanged,
        .executedWithAdmittedDivergence,
        .executionFailedContained,
        .containmentBreach,
        .containmentUnknown,
    ])
    func everyNoncontainedOutcomeHasAClosedExitStatus(
        _ outcome: HomebrewContainmentOutcomeV1
    ) {
        let presentation = HomebrewContainmentCommandPresentation(outcome: outcome)

        #expect(presentation.standardOutput == "\(outcome.rawValue)\n")
        #expect(presentation.exitStatus != EXIT_SUCCESS)
    }

    @Test("only executed-contained has a successful exit status")
    func onlyExecutedContainedExitsSuccessfully() {
        let presentation = HomebrewContainmentCommandPresentation(
            outcome: .executedContained
        )

        #expect(presentation.standardOutput == "executed-contained\n")
        #expect(presentation.exitStatus == EXIT_SUCCESS)
    }

    @Test("a pending report keeps the closed containment outcome and exits nonzero")
    func pendingReportHasClosedPresentation() {
        let presentation = HomebrewContainmentCommandPresentation(
            outcome: .executedContained,
            reportDeliveryPending: true
        )

        #expect(presentation.standardOutput == "executed-contained\n")
        #expect(presentation.exitStatus != EXIT_SUCCESS)
        // A distinct status, so a caller that reads only the outcome line
        // cannot mistake an unrecorded or unexecuted change for success.
        #expect(presentation.exitStatus == EX_TEMPFAIL)
    }
}

private final class LocalInvocationGateDirectoryFixture: @unchecked Sendable {
    let path: String

    init() throws {
        path = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(
                path: "brewmdm-containment-gate-\(UUID().uuidString)",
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
            throw LocalInvocationTestError.unexpectedCall
        }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private actor UnavailableLocalPolicyProvider: HomebrewPolicyEnforcementContextProviding {
    private(set) var requestCount = 0

    func enforcementContext() throws -> PolicyEnforcementContext {
        requestCount += 1
        throw LocalInvocationTestError.unexpectedCall
    }
}

private struct PermissiveLocalInvocationGate: HomebrewContainmentInvocationGating {
    func acquire() -> any HomebrewContainmentInvocationLease {
        PermissiveLocalInvocationLease()
    }
}

private final class PermissiveLocalInvocationLease:
    HomebrewContainmentInvocationLease, @unchecked Sendable
{
    func release() {}
}

private actor UnexpectedLocalPredictor: HomebrewDependencyPlanPredicting {
    private(set) var callCount = 0

    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) throws -> HomebrewDependencyPlanV2 {
        callCount += 1
        throw LocalInvocationTestError.unexpectedCall
    }
}

private actor UnexpectedLocalStateCollector: HomebrewAuthoritativeStateCollecting {
    private(set) var callCount = 0

    func collect() throws -> HomebrewAuthoritativePackageState {
        callCount += 1
        throw LocalInvocationTestError.unexpectedCall
    }
}

private actor UnexpectedLocalExecutor: HomebrewFixedOperationExecuting {
    private(set) var callCount = 0

    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) throws {
        callCount += 1
        throw LocalInvocationTestError.unexpectedCall
    }
}

private actor UnexpectedLocalReportSink: HomebrewContainmentReportSinking {
    private(set) var callCount = 0

    func submit(_ report: HomebrewContainmentReportV1) throws {
        callCount += 1
        throw LocalInvocationTestError.unexpectedCall
    }
}

private enum LocalInvocationTestError: Error {
    case unexpectedCall
}
