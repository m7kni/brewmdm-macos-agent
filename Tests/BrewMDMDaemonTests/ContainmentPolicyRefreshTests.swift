import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("containment policy refresh routing")
struct ContainmentPolicyRefreshTests {
    @Test("two containment invocations use one daemon-held session inside its reuse window")
    func twoInvocationsUseOneDaemonHeldSession() async throws {
        let daemon = DaemonHeldSessionRefresher()
        let direct = RefreshRecorder()
        let router = BrewMDMContainmentPolicyRefreshCoordinator(
            daemon: daemon,
            direct: direct,
            deadline: immediateDeadline
        )

        try await router.refresh()
        try await router.refresh()

        #expect(await daemon.sessionMintCount == 1)
        #expect(await daemon.refreshCount == 2)
        #expect(await direct.refreshCount == 0)
    }

    @Test("unavailable, refused, and deadline-expired daemon routes direct mint without waiting")
    func failedDaemonRoutesUseDirectMint() async throws {
        for failure in [
            BrewMDMContainmentPolicyRefreshError.unavailable,
            .refused,
            .deadlineExceeded,
        ] {
            let daemon = RefreshRecorder(error: failure)
            let direct = RefreshRecorder()
            let router = BrewMDMContainmentPolicyRefreshCoordinator(
                daemon: daemon,
                direct: direct,
                deadline: { operation in
                    if failure == .deadlineExceeded {
                        throw BrewMDMContainmentPolicyRefreshError.deadlineExceeded
                    }
                    try await operation()
                }
            )

            try await router.refresh()

            #expect(await direct.refreshCount == 1)
        }
    }

    @Test("a daemon answer of no assigned policy is final and mints no direct session")
    func noAssignedPolicyDoesNotFallThroughToDirectMint() async {
        let direct = RefreshRecorder()
        let router = BrewMDMContainmentPolicyRefreshCoordinator(
            daemon: NoAssignedPolicyRefresher(),
            direct: direct,
            deadline: immediateDeadline
        )

        await #expect(throws: PolicyRefreshError.noPolicyAssigned) { try await router.refresh() }
        #expect(await direct.refreshCount == 0)
    }

    @Test("the daemon's local reply carries no assigned policy to the containment caller")
    func noAssignedPolicyCrossesLocalIPC() async {
        let adapter = BrewMDMContainmentDaemonPolicyRefreshAdapter(client: RepliedClient())

        await #expect(throws: PolicyRefreshError.noPolicyAssigned) {
            try await adapter.refreshPolicy()
        }
    }

    @Test("the default daemon deadline is the transport's own end-to-end request ceiling")
    func defaultDeadlineMirrorsTheTransportResourceTimeout() {
        // The daemon refreshes over the network on the caller's behalf, so this
        // bound detects a wedged daemon process and nothing else. A sub-second
        // value would expire on every healthy remote endpoint and send every
        // containment run down the direct-mint path, which is the churn this
        // route exists to remove. Fail here rather than regress that silently.
        #expect(
            BrewMDMContainmentPolicyRefreshCoordinator.defaultDeadlineInterval
                == URLSessionAgentHTTPTransport.defaultResourceTimeoutInterval
        )
        #expect(BrewMDMContainmentPolicyRefreshCoordinator.defaultDeadlineInterval == 60)
    }

    @Test("the real default deadline tolerates a daemon refresh slower than a local IPC hop")
    func defaultDeadlineToleratesNetworkLatency() async throws {
        // The assertion above pins the named constant; this one pins the timer
        // that actually runs, by taking the uninjected default path. It is the
        // one that fails if the sleep is edited back to a sub-second literal.
        let daemon = SlowRefresher(delay: .milliseconds(300))
        let direct = RefreshRecorder()
        let router = BrewMDMContainmentPolicyRefreshCoordinator(daemon: daemon, direct: direct)

        try await router.refresh()

        #expect(await daemon.refreshCount == 1)
        #expect(await direct.refreshCount == 0)
    }

    @Test("cancelling the caller does not mint a credential for the abandoned refresh")
    func cancellationDoesNotFallThroughToDirectMint() async throws {
        let daemon = SlowRefresher(delay: .seconds(5))
        let direct = RefreshRecorder()
        let router = BrewMDMContainmentPolicyRefreshCoordinator(daemon: daemon, direct: direct)

        let refresh = Task { try await router.refresh() }
        try await Task.sleep(for: .milliseconds(50))
        refresh.cancel()

        await #expect(throws: CancellationError.self) { try await refresh.value }
        #expect(await direct.refreshCount == 0)
        #expect(await daemon.refreshCount == 0)
    }
}

private struct NoAssignedPolicyRefresher: BrewMDMContainmentPolicyRefreshing {
    func refreshPolicy() async throws { throw PolicyRefreshError.noPolicyAssigned }
}

private struct RepliedClient: BrewMDMDaemonPolicyRefreshRequesting {
    func refreshPolicy() async throws {
        let identifier = UUID()
        _ = try BrewMDMDaemonPolicyRefreshReplyValidator.validate(
            .init(requestIdentifier: identifier, outcome: .noPolicyAssigned), for: identifier)
    }
}

private actor SlowRefresher: BrewMDMContainmentPolicyRefreshing {
    private let delay: Duration
    private(set) var refreshCount = 0

    init(delay: Duration) { self.delay = delay }

    func refreshPolicy() async throws {
        try await Task.sleep(for: delay)
        refreshCount += 1
    }
}

private actor DaemonHeldSessionRefresher: BrewMDMContainmentPolicyRefreshing {
    private(set) var sessionMintCount = 0
    private(set) var refreshCount = 0

    func refreshPolicy() async throws {
        if sessionMintCount == 0 { sessionMintCount = 1 }
        refreshCount += 1
    }
}

private actor RefreshRecorder: BrewMDMContainmentPolicyRefreshing {
    private let error: BrewMDMContainmentPolicyRefreshError?
    private(set) var refreshCount = 0

    init(error: BrewMDMContainmentPolicyRefreshError? = nil) {
        self.error = error
    }

    func refreshPolicy() async throws {
        refreshCount += 1
        if let error { throw error }
    }
}

private func immediateDeadline(
    _ operation: @escaping @Sendable () async throws -> Void
) async throws {
    try await operation()
}
