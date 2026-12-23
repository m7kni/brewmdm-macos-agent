import BrewMDMDeviceIdentity
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation
import Synchronization

package enum BrewMDMContainmentPolicyRefreshError: Error, Equatable, Sendable {
    case unavailable
    case refused
    case deadlineExceeded
}

package protocol BrewMDMContainmentPolicyRefreshing: Sendable {
    func refreshPolicy() async throws
}

package struct BrewMDMContainmentPolicyRefreshCoordinator: Sendable {
    package typealias Deadline = @Sendable (
        @escaping @Sendable () async throws -> Void
    ) async throws -> Void

    /// The daemon request is bounded, but the daemon performs a control-plane
    /// round trip on the caller's behalf, so the bound must be a network bound
    /// rather than a local-IPC one: a remote endpoint may sit on a mobile, wifi
    /// or satellite link. It mirrors the transport's own end-to-end ceiling for
    /// a single request, so the deadline only ever fires on a wedged daemon
    /// process, never on a healthy daemon over a slow link. Pinned by test.
    package static let defaultDeadlineInterval: TimeInterval =
        URLSessionAgentHTTPTransport.defaultResourceTimeoutInterval

    private let daemon: any BrewMDMContainmentPolicyRefreshing
    private let direct: any BrewMDMContainmentPolicyRefreshing
    private let deadline: Deadline

    package init(
        daemon: any BrewMDMContainmentPolicyRefreshing,
        direct: any BrewMDMContainmentPolicyRefreshing,
        deadline: @escaping Deadline = Self.withDefaultDeadline
    ) {
        self.daemon = daemon
        self.direct = direct
        self.deadline = deadline
    }

    package func refresh() async throws {
        do {
            try await deadline { try await daemon.refreshPolicy() }
        } catch is CancellationError {
            // Caller cancellation is not a daemon failure. Falling through here
            // would mint a credential and run a network refresh for work the
            // caller has already abandoned.
            throw CancellationError()
        } catch PolicyRefreshError.noPolicyAssigned {
            // The daemon reached the control plane and this is its answer.
            // Asking again with a new session cannot change it.
            throw PolicyRefreshError.noPolicyAssigned
        } catch {
            try await direct.refreshPolicy()
        }
    }

    private static func withDefaultDeadline(
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        let resolution = DeadlineResolution()
        let handles = DeadlineTaskHandles()
        try await withTaskCancellationHandler(operation: {
            // Both child tasks are unstructured and so do not inherit
            // cancellation. Cancel them once this call resolves, by any route,
            // so the timer does not linger for the whole deadline interval.
            defer { handles.cancelAll() }
            try await withCheckedThrowingContinuation { continuation in
                resolution.install(continuation)
                let attempt = Task {
                    do {
                        try await operation()
                        resolution.resume(.success(()))
                    } catch {
                        resolution.resume(.failure(error))
                    }
                }
                let timer = Task {
                    try? await Task.sleep(for: .seconds(Self.defaultDeadlineInterval))
                    if resolution.claim() {
                        attempt.cancel()
                        resolution.resumeClaimed(.failure(
                            BrewMDMContainmentPolicyRefreshError.deadlineExceeded
                        ))
                    }
                }
                handles.store(attempt)
                handles.store(timer)
            }
        }, onCancel: {
            // Claim the resolution with the cancellation first. Cancelling the
            // attempt before claiming lets its own catch resume with a daemon
            // error, which the caller would then treat as a fallback trigger.
            resolution.resume(.failure(CancellationError()))
            handles.cancelAll()
        })
    }
}

package struct HomebrewRemotePolicyRefresher:
    HomebrewContainmentRemotePolicyRefreshing, Sendable
{
    let custodian: BrewMDMEnrollmentCustodian
    let bindingStore: any BrewMDMEnrollmentBindingStoring
    let store: DarwinAtomicPolicyTrustStore
    let keyProvider: any DeviceIdentityKeyProvider
    let statusStore: BrewMDMDaemonStatusStore

    package init(
        custodian: BrewMDMEnrollmentCustodian,
        bindingStore: any BrewMDMEnrollmentBindingStoring,
        store: DarwinAtomicPolicyTrustStore,
        keyProvider: any DeviceIdentityKeyProvider,
        statusStore: BrewMDMDaemonStatusStore
    ) {
        self.custodian = custodian
        self.bindingStore = bindingStore
        self.store = store
        self.keyProvider = keyProvider
        self.statusStore = statusStore
    }

    package func refresh() async throws {
        _ = try await refreshAndReturnAcceptance()
    }

    func refreshAndReturnAcceptance() async throws -> PolicyTrustAcceptance {
        try await refreshOnline(scriptSession: nil).acceptance
    }

    func refreshOnline(scriptSession: DeviceSessionCredential?) async throws -> (acceptance: PolicyTrustAcceptance, original: Data?) {
        let signingKey = try await keyProvider.loadOrCreateSigningKey()
        let binding = try bindingStore.read(
            verifyingWith: try await signingKey.publicKeyX963()
        )
        let origin = try await custodian.reportingOrigin()
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
        let acknowledgementReporter = PolicyApplicationAcknowledgementReporter(
            sessionAcquirer: custodian,
            transport: transport,
            journal: DarwinPolicyApplicationAcknowledgementJournal.shared
        )
        let versionLockReceiptReporter = VersionLockApplicationReceiptReporter(
            sessionAcquirer: custodian, transport: transport,
            journal: DarwinVersionLockApplicationReceiptJournal.shared,
            identity: try binding.versionLockReceiptIdentity(), signingKey: signingKey
        )
        await acknowledgementReporter.flushPending()
        await versionLockReceiptReporter.flushPending()
        let client = PolicyRefreshClient(
            sessionAcquirer: custodian,
            transport: transport,
            store: store,
            acknowledgementReporter: acknowledgementReporter,
            versionLockReceiptReporter: versionLockReceiptReporter
        )
        do {
            let refreshed = try await client.refreshOnline(
                authority: try binding.policyBootstrapAuthority(), scriptSession: scriptSession
            )
            statusStore.recordPolicyRefresh(failure: nil)
            return refreshed
        } catch let error as PolicyRefreshError {
            statusStore.recordPolicyRefresh(failure: error)
            throw error
        }
    }
}

package struct BrewMDMDaemonPolicyRefreshPerformer: BrewMDMDaemonPolicyRefreshPerforming {
    private let refresher: HomebrewRemotePolicyRefresher

    package init(refresher: HomebrewRemotePolicyRefresher) {
        self.refresher = refresher
    }

    package func refreshPolicy() async -> BrewMDMDaemonPolicyRefreshOutcome {
        do {
            try await refresher.refresh()
            return .refreshed
        } catch PolicyRefreshError.noPolicyAssigned {
            return .noPolicyAssigned
        } catch {
            return .failed
        }
    }
}

/// The daemon route as the containment process sees it over local IPC.
package struct BrewMDMContainmentDaemonPolicyRefreshAdapter: BrewMDMContainmentPolicyRefreshing {
    private let client: any BrewMDMDaemonPolicyRefreshRequesting

    package init(client: any BrewMDMDaemonPolicyRefreshRequesting) {
        self.client = client
    }

    package func refreshPolicy() async throws {
        do {
            try await client.refreshPolicy()
        } catch BrewMDMDaemonPolicyRefreshClientError.noPolicyAssigned {
            throw PolicyRefreshError.noPolicyAssigned
        } catch {
            throw BrewMDMContainmentPolicyRefreshError.unavailable
        }
    }
}

private final class DeadlineResolution: Sendable {
    private struct State: Sendable {
        var resolved = false
        var continuation: CheckedContinuation<Void, Error>?
        var pending: Result<Void, Error>?
    }

    private let state = Mutex(State())

    /// A cancellation handler can fire before the continuation exists. Deliver
    /// whatever was recorded in that window rather than dropping it, which
    /// would leave the continuation resolved-but-never-resumed and hang.
    func install(_ continuation: CheckedContinuation<Void, Error>) {
        let pending = state.withLock { state -> Result<Void, Error>? in
            guard let pending = state.pending else {
                state.continuation = continuation
                return nil
            }
            state.pending = nil
            return pending
        }
        if let pending { Self.deliver(pending, to: continuation) }
    }

    func claim() -> Bool {
        state.withLock { state in
            guard !state.resolved else { return false }
            state.resolved = true
            return true
        }
    }

    func resume(_ result: Result<Void, Error>) {
        guard claim() else { return }
        resumeClaimed(result)
    }

    func resumeClaimed(_ result: Result<Void, Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Error>? in
            guard let continuation = state.continuation else {
                state.pending = result
                return nil
            }
            state.continuation = nil
            return continuation
        }
        if let continuation { Self.deliver(result, to: continuation) }
    }

    private static func deliver(
        _ result: Result<Void, Error>,
        to continuation: CheckedContinuation<Void, Error>
    ) {
        switch result {
        case .success: continuation.resume()
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}

private final class DeadlineTaskHandles: Sendable {
    private struct State: Sendable {
        var handles: [Task<Void, Never>] = []
        var cancelled = false
    }

    private let state = Mutex(State())

    func store(_ handle: Task<Void, Never>) {
        let shouldCancel = state.withLock { state in
            guard !state.cancelled else { return true }
            state.handles.append(handle)
            return false
        }
        if shouldCancel { handle.cancel() }
    }

    func cancelAll() {
        let outstanding = state.withLock { state -> [Task<Void, Never>] in
            let outstanding = state.handles
            state.handles = []
            state.cancelled = true
            return outstanding
        }
        for handle in outstanding { handle.cancel() }
    }
}
