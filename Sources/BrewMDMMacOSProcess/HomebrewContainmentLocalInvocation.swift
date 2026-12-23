import BrewMDMProtocol
import Darwin
import Foundation

package struct HomebrewContainmentLocalInvocation: Equatable, Sendable {
    package let operation: HomebrewContainmentOperation
    package let target: HomebrewPackageReferenceV1

    package static func parse(
        commandArguments: [String]
    ) throws -> HomebrewContainmentLocalInvocation {
        guard commandArguments.count == 3 else {
            throw HomebrewContainmentLocalInvocationError.invalidInvocation
        }

        let operation: HomebrewContainmentOperation
        switch commandArguments[0] {
        case "install":
            operation = .install
        case "upgrade":
            operation = .upgrade
        case "uninstall":
            operation = .uninstall
        default:
            throw HomebrewContainmentLocalInvocationError.invalidInvocation
        }

        guard let kind = HomebrewPackageKindV1(rawValue: commandArguments[1]) else {
            throw HomebrewContainmentLocalInvocationError.invalidInvocation
        }
        // A user's forwarded `brew upgrade` (macos-agent #440) names a formula.
        // Cask upgrade stays a policy-admitted remote operation only.
        guard !(operation == .upgrade && kind == .cask) else {
            throw HomebrewContainmentLocalInvocationError.invalidInvocation
        }
        let target = HomebrewPackageReferenceV1(
            kind: kind,
            identity: commandArguments[2]
        )
        do {
            guard try canonicalizeHomebrewPackageReferencesV1([target]) == [target] else {
                throw HomebrewContainmentLocalInvocationError.invalidInvocation
            }
        } catch {
            throw HomebrewContainmentLocalInvocationError.invalidInvocation
        }

        return HomebrewContainmentLocalInvocation(
            operation: operation,
            target: target
        )
    }
}

package enum HomebrewContainmentLocalInvocationError: Error, Equatable, Sendable {
    case invalidInvocation
}

package struct HomebrewContainmentCommandPresentation: Equatable, Sendable {
    // Local executor IPC only. Not a protocol containment report outcome.
    package static let fleetLocalWritesRefusalLine = "fleet-local-homebrew-writes-denied"

    package let standardOutput: String
    package let exitStatus: Int32

    package init(result: HomebrewContainmentExecutionResult) {
        self.init(
            outcome: result.outcome, reportDeliveryPending: result.reportDeliveryPending,
            localWritesDenied: result.localWritesDenied, localAnswer: result.localAnswer
        )
    }

    package init(outcome: HomebrewContainmentOutcomeV1, reportDeliveryPending: Bool = false) {
        self.init(
            outcome: outcome, reportDeliveryPending: reportDeliveryPending, localWritesDenied: false, localAnswer: nil
        )
    }

    private init(
        outcome: HomebrewContainmentOutcomeV1, reportDeliveryPending: Bool, localWritesDenied: Bool,
        localAnswer: HomebrewContainmentLocalAnswer?
    ) {
        if let localAnswer, !reportDeliveryPending {
            standardOutput = localAnswer.rawValue + "\n"
            exitStatus = localAnswer == .alreadyCurrent ? EXIT_SUCCESS : EXIT_FAILURE
            return
        }
        if localWritesDenied, !reportDeliveryPending {
            standardOutput = Self.fleetLocalWritesRefusalLine + "\n"
            exitStatus = EXIT_FAILURE
            return
        }
        standardOutput = "\(outcome.rawValue)\n"
        // A pending report means this change, or an earlier one whose outcome
        // is printed, is not yet recorded; it gets its own status.
        if reportDeliveryPending {
            exitStatus = EX_TEMPFAIL
        } else {
            exitStatus = outcome == .executedContained ? EXIT_SUCCESS : EXIT_FAILURE
        }
    }
}

package struct HomebrewContainmentLocalInvocationRunner: Sendable {
    private let coordinator: HomebrewContainmentCoordinator
    private let invocationGate: any HomebrewContainmentInvocationGating

    package init(
        policyProvider: any HomebrewPolicyEnforcementContextProviding,
        predictor: any HomebrewDependencyPlanPredicting,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        executor: any HomebrewFixedOperationExecuting,
        reportSink: any HomebrewContainmentReportSinking,
        reportLatch: any HomebrewContainmentReportLatching =
            VolatileHomebrewContainmentReportLatch(),
        invocationGate: any HomebrewContainmentInvocationGating =
            DarwinHomebrewContainmentInvocationGate(),
        mirrorAdmission: any HomebrewMirrorAdmitting
    ) {
        coordinator = HomebrewContainmentCoordinator(
            policyProvider: policyProvider,
            predictor: predictor,
            stateCollector: stateCollector,
            executor: executor,
            reportSink: reportSink,
            reportLatch: reportLatch,
            mirrorAdmission: mirrorAdmission
        )
        self.invocationGate = invocationGate
    }

    package func run(
        commandArguments: [String],
        executionID: UUID
    ) async throws -> HomebrewContainmentExecutionResult {
        let invocation = try HomebrewContainmentLocalInvocation.parse(
            commandArguments: commandArguments
        )
        let lease = try invocationGate.acquire()
        defer { lease.release() }
        return try await coordinator.execute(
            executionID: executionID,
            operation: invocation.operation,
            target: invocation.target
        )
    }
}
