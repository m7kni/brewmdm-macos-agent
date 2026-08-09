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

extension HomebrewContainmentRemoteOperationAdapter: HomebrewRemoteOperationWorkerRunning {}

package enum HomebrewRemoteOperationWorkerCycleOutcome: Equatable, Sendable {
    case cancelled
    case immediateRepoll
    case recoveryRetry(afterSeconds: UInt64)
    case operationProcessed
}

// Remote work remains inside the daemon. This type owns only cycle ordering and
// durable-offer handoff; it has no process, credential, URL, or launchd authority.
package struct HomebrewRemoteOperationWorker: Sendable {
    private let client: HomebrewRemoteOperationClient
    private let committer: HomebrewRemoteOperationJournalCommitter
    private let runner: any HomebrewRemoteOperationWorkerRunning

    package init(
        client: HomebrewRemoteOperationClient,
        committer: HomebrewRemoteOperationJournalCommitter,
        adapter: HomebrewContainmentRemoteOperationAdapter
    ) {
        self.init(client: client, committer: committer, runner: adapter)
    }

    package init(
        client: HomebrewRemoteOperationClient,
        committer: HomebrewRemoteOperationJournalCommitter,
        runner: any HomebrewRemoteOperationWorkerRunning
    ) {
        self.client = client
        self.committer = committer
        self.runner = runner
    }

    package func runCycle() async -> HomebrewRemoteOperationWorkerCycleOutcome {
        guard !Task.isCancelled else { return .cancelled }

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
                guard outcomeAllowsPolling(outcome) else { return recoveryRetry }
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

        let offer: OperationOfferV1?
        do {
            offer = try await client.receiveOffer()
        } catch {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }
        guard let offer else { return .immediateRepoll }
        guard !Task.isCancelled else { return .cancelled }

        do {
            let operation = try committer.persistReceivedOffer(offer)
            guard !Task.isCancelled else { return .cancelled }
            let outcome = try await runner.run(operation)
            return outcomeAllowsPolling(outcome) ? .operationProcessed : recoveryRetry
        } catch {
            return Task.isCancelled ? .cancelled : recoveryRetry
        }
    }

    private var recoveryRetry: HomebrewRemoteOperationWorkerCycleOutcome {
        .recoveryRetry(afterSeconds: OperationTransportLimitsV1.recoveryPollSeconds)
    }

    private func drainPendingResult() async -> Bool {
        do {
            try await committer.deliverPendingResult()
            return true
        } catch {
            return false
        }
    }

  private func drainPendingOutput() async -> Bool {
    do {
      try await committer.deliverPendingOutput()
      return true
    } catch {
      return false
    }
  }

    private func drainPendingFailure() async -> Bool {
        do {
            try await committer.deliverPendingFailure()
            return true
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
             .targetAuthorityChanged, .policyChanged:
            return false
        }
    }
}
