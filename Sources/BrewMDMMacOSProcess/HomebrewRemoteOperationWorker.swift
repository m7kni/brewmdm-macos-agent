import BrewMDMProtocol
import Foundation

// This small seam makes the worker testable without manufacturing an alternate
// mutation path. Production supplies HomebrewContainmentRemoteOperationAdapter,
// whose only execution boundary is the existing containment coordinator.
package protocol HomebrewRemoteOperationWorkerRunning: Sendable {
    func run(
        _ operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewContainmentRemoteOperationDisposition
}

// Commands are a distinct non-mutating execution capability.  This protocol
// lets the sole offer poller dispatch them without granting the mutation worker
// access to the command executor or journal.
package protocol HomebrewRemoteCommandWorkerRunning: Sendable {
    func drain() async -> Bool
    func run(_ offer: CommandOfferV1) async -> Bool
    func hasGivenUp(_ offer: CommandOfferV1) -> Bool
}

extension HomebrewRemoteCommandWorkerRunning {
    package func hasGivenUp(_: CommandOfferV1) -> Bool { false }
}

// Tap offers remain a distinct journal authority.  In particular, they cannot
// be handed to the package committer merely because their delivery route is
// shared with ordinary operations.
package protocol HomebrewRemoteTapWorkerRunning: Sendable {
    func drain() async -> Bool
    func run(_ offer: TapOperationOfferV1, exactOfferBytes: Data) async -> Bool
    func policyConvergenceOpportunity(_ action: @escaping @Sendable () async -> Void) async throws
}

/// Refreshes policy independently of remote-operation delivery, so an
/// already-running daemon can converge when no operation is offered.
package protocol HomebrewRemotePolicyConvergenceRefreshing: Sendable {
    func refresh() async
}

private struct NoCommandWorker: HomebrewRemoteCommandWorkerRunning {
    func drain() async -> Bool { true }
    func run(_: CommandOfferV1) async -> Bool { false }
}

private struct NoTapWorker: HomebrewRemoteTapWorkerRunning {
    func drain() async -> Bool { true }
    func run(_: TapOperationOfferV1, exactOfferBytes _: Data) async -> Bool { false }
    func policyConvergenceOpportunity(_ action: @escaping @Sendable () async -> Void) async throws { await action() }
}

private struct NoPolicyConvergenceRefresher: HomebrewRemotePolicyConvergenceRefreshing {
    func refresh() async {}
}

extension HomebrewContainmentRemoteOperationAdapter: HomebrewRemoteOperationWorkerRunning {}

package enum HomebrewRemoteOperationWorkerCycleOutcome: Equatable, Sendable {
    case cancelled
    case immediateRepoll
    case recoveryRetry(afterSeconds: UInt64)
    case unsupportedRecoveryVersion
    case operationProcessed
}

// Remote work remains inside the daemon. This type owns only cycle ordering and
// durable-offer handoff; it has no process, credential, URL, or launchd authority.
package struct HomebrewRemoteOperationWorker: Sendable {
    private let client: HomebrewRemoteOperationClient
    private let committer: HomebrewRemoteOperationJournalCommitter
    private let runner: any HomebrewRemoteOperationWorkerRunning
    private let commandWorker: any HomebrewRemoteCommandWorkerRunning
    private let commandTelemetryReporter: @Sendable (CommandOfferV1) async -> Void
    private let tapWorker: any HomebrewRemoteTapWorkerRunning
    private let policyConvergenceRefresher: any HomebrewRemotePolicyConvergenceRefreshing
    private let upgradeSafetyDrainer: any HomebrewRemoteUpgradeSafetyDraining
    /// Told whether an unsettled report or receipt is holding package work.
    private let reportWaiting: @Sendable (Bool) -> Void

    package init(
        client: HomebrewRemoteOperationClient,
        committer: HomebrewRemoteOperationJournalCommitter,
        adapter: HomebrewContainmentRemoteOperationAdapter,
        commandWorker: any HomebrewRemoteCommandWorkerRunning = NoCommandWorker(),
        commandTelemetryReporter: @escaping @Sendable (CommandOfferV1) async -> Void = { _ in },
        tapWorker: any HomebrewRemoteTapWorkerRunning = NoTapWorker(),
        policyConvergenceRefresher: any HomebrewRemotePolicyConvergenceRefreshing =
            NoPolicyConvergenceRefresher(),
        upgradeSafetyDrainer: any HomebrewRemoteUpgradeSafetyDraining = NoUpgradeSafetyDrainer()
    ) {
        self.init(
            client: client, committer: committer, runner: adapter,
            commandWorker: commandWorker, commandTelemetryReporter: commandTelemetryReporter,
            tapWorker: tapWorker,
            policyConvergenceRefresher: policyConvergenceRefresher,
            upgradeSafetyDrainer: upgradeSafetyDrainer
        )
    }

    package init(
        client: HomebrewRemoteOperationClient,
        committer: HomebrewRemoteOperationJournalCommitter,
        runner: any HomebrewRemoteOperationWorkerRunning,
        commandWorker: any HomebrewRemoteCommandWorkerRunning = NoCommandWorker(),
        commandTelemetryReporter: @escaping @Sendable (CommandOfferV1) async -> Void = { _ in },
        tapWorker: any HomebrewRemoteTapWorkerRunning = NoTapWorker(),
        policyConvergenceRefresher: any HomebrewRemotePolicyConvergenceRefreshing =
            NoPolicyConvergenceRefresher(),
        upgradeSafetyDrainer: any HomebrewRemoteUpgradeSafetyDraining = NoUpgradeSafetyDrainer(),
        reportWaiting: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        self.client = client
        self.committer = committer
        self.runner = runner
        self.commandWorker = commandWorker
        self.commandTelemetryReporter = commandTelemetryReporter
        self.tapWorker = tapWorker
        self.policyConvergenceRefresher = policyConvergenceRefresher
        self.upgradeSafetyDrainer = upgradeSafetyDrainer
        self.reportWaiting = reportWaiting
    }

    package func runCycle() async -> HomebrewRemoteOperationWorkerCycleOutcome {
        guard !Task.isCancelled else { return .cancelled }

        do {
            try committer.validateRecoveryCompatibility()
        } catch HomebrewRemoteOperationJournalError.unsupportedRecoveryVersion {
            return .unsupportedRecoveryVersion
        } catch { return recoveryRetry }

        // Start no more than one tap transition before this cycle's policy
        // opportunity. An in-flight transition blocks successors, not policy.
        let tapReady = await tapWorker.drain()
        do {
            try await tapWorker.policyConvergenceOpportunity {
                await policyConvergenceRefresher.refresh()
            }
        } catch { return recoveryRetry }
        guard !Task.isCancelled else { return .cancelled }

        // Command output/result/failure receipts are durable predecessors of
        // every successor offer, just like mutation receipts.
        guard await commandWorker.drain(), !Task.isCancelled else {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }

        // A prior tap receipt is just as terminal as a package or command
        // receipt.  It must drain before polling any successor.
        guard tapReady, !Task.isCancelled else {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }

        // Pending upgrade-safety status transitions carry durable state and must
        // drain before starting or polling a successor offer.
        guard await upgradeSafetyDrainer.drainPendingDeliveries(), !Task.isCancelled else {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }

        // A terminal prelaunch/post-start failure binds the server's immutable
        // target state. It must be received before result recovery or any poll.
        guard await drainPendingFailure(), !Task.isCancelled else {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }

    // Output receipt is a strict predecessor of a result receipt. A
    // restarted worker replays only the exact durable chunk bytes.
    guard await drainPendingOutput(), !Task.isCancelled else {
      return Task.isCancelled ? .cancelled : recoveryRetry
    }

        // Result receipts are the terminal replay boundary. Drain before any
        // recovery or polling so an undelivered old result cannot be overtaken.
        guard await drainPendingResult(), !Task.isCancelled else {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }

        guard await drainPendingFailure(), !Task.isCancelled else {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }

    guard await drainPendingOutput(), !Task.isCancelled else {
      return Task.isCancelled ? .cancelled : recoveryRetry
    }

        do {
            if let recovered = try committer.recoverOperation() {
                let outcome = try await runner.run(recovered)
                guard !Task.isCancelled else { return .cancelled }
                if case .reportDeliveryPending = outcome {
                    try await waitForReport()
                    return recoveryRetry
                }
                reportWaiting(false)
                if case .upgradeSafetyDeferred(let retryAfterSeconds, _) = outcome {
                    return .recoveryRetry(afterSeconds: max(1, retryAfterSeconds))
                }
                guard outcomeAllowsPolling(outcome) else { return recoveryRetry }
            } else {
                reportWaiting(false)
            }
        } catch {
            return recoveryRetry
        }

        // Recovery itself may durably classify a post-start failure. Its failure
        // receipt remains the authority boundary and cannot be overtaken by a
        // result replay or a successor offer.
        guard await drainPendingFailure(), !Task.isCancelled else {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }

        // Running recovery may have durably produced a result. Never poll ahead
        // of its receipt, even when the runner's local work is otherwise done.
        guard await drainPendingResult(), !Task.isCancelled else {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }

        let offer: HomebrewRemoteOffer?
        do {
            offer = try await client.receiveNextOffer(skippingCommand: { [commandWorker] in
                commandWorker.hasGivenUp($0)
            })
        } catch {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }
        guard let offer else { return .immediateRepoll }
        guard !Task.isCancelled else { return .cancelled }

        switch offer {
        case .command(let command):
            return await run(command) ? .operationProcessed : recoveryRetry
        case .operation(let operation):
            do {
                let remoteOperation = try committer.persistReceivedOffer(operation)
                guard !Task.isCancelled else { return .cancelled }
                let outcome = try await runner.run(remoteOperation)
                if case .upgradeSafetyDeferred(let retryAfterSeconds, _) = outcome {
                    return .recoveryRetry(afterSeconds: max(1, retryAfterSeconds))
                }
                return outcomeAllowsPolling(outcome) ? .operationProcessed : recoveryRetry
            } catch {
                return Task.isCancelled ? .cancelled : recoveryRetry
            }
        case .tap(let tap, let exactOfferBytes):
            return await tapWorker.run(tap, exactOfferBytes: exactOfferBytes)
                ? .operationProcessed : recoveryRetry
        }
    }

    // Reporting is detached from command processing: a telemetry outage must
    // not delay or alter the read-only invocation.
    private func run(_ command: CommandOfferV1) async -> Bool {
        let processed = await commandWorker.run(command)
        Task { await commandTelemetryReporter(command) }
        return processed
    }

    private var recoveryRetry: HomebrewRemoteOperationWorkerCycleOutcome {
        .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds)
    }

    /// Holds package work and taps, because a new offer would replace the journal
    /// that holds the unsettled report. A command only reads, so it still runs.
    private func waitForReport() async throws {
        reportWaiting(true)
        if let command = try await client.receiveCommandOffer(skipping: { [commandWorker] in
            commandWorker.hasGivenUp($0)
        }) {
            _ = await run(command)
        }
    }

    private func drainPendingOutput() async -> Bool {
        await drain { try await committer.deliverPendingOutput() }
    }

    private func drainPendingResult() async -> Bool {
        await drain { try await committer.deliverPendingResult() }
    }

    private func drainPendingFailure() async -> Bool {
        await drain { try await committer.deliverPendingFailure() }
    }

    /// A receipt the server refuses is waited for like a refused report. One
    /// that did not arrive is only sent again.
    private func drain(_ deliver: () async throws -> Void) async -> Bool {
        do {
            try await deliver()
            return true
        } catch HomebrewRemoteOperationClientError.refused,
                HomebrewRemoteOperationClientError.unauthorized {
            try? await waitForReport()
            return false
        } catch {
            return false
        }
    }

    private func outcomeAllowsPolling(
        _ outcome: HomebrewContainmentRemoteOperationDisposition
    ) -> Bool {
        switch outcome {
        case .terminalReplay, .recoveredPendingReport:
            return true
        case .executed(let result):
            return !result.reportDeliveryPending
        case .reportDeliveryPending, .reportRecoveryUnavailableOrCorrupt,
             .startOutcomeUnknown, .journalAuthorityUnavailableOrCorrupt,
             .targetAuthorityChanged, .policyChanged, .upgradeSafetyDeferred:
            return false
        }
    }
}
