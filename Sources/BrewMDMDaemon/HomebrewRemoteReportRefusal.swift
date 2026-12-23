import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMProtocol
import BrewMDMReportingTransport

extension HomebrewRemoteAuthenticatedTransport {
    /// Polls for an operation offer with the current session, acquiring another
    /// when the server has refused it. Any offer is left for the next cycle.
    func confirmSession() async throws {
        _ = try await authenticatedRequest { transport, credential in
            try await transport.longPollOperationOffer(credential: credential)
        }
    }

    /// As `authenticatedRequest`, for a route that also answers 401 about one
    /// report. A 401 is passed on as a refusal only once a poll with a new
    /// session is answered.
    func confirmedRequest<Result: Sendable>(
        _ request: @escaping @Sendable (
            URLSessionAgentHTTPTransport,
            DeviceSessionCredential
        ) async throws -> Result
    ) async throws -> Result {
        try await Self.confirmingRefusal(
            { try await authenticatedRequest(request) },
            confirmSession: { try await confirmSession() }
        )
    }

    package static func confirmingRefusal<Result>(
        _ request: () async throws -> Result,
        confirmSession: () async throws -> Void
    ) async throws -> Result {
        do {
            return try await request()
        } catch AgentOperationAuthenticationError.unauthorized {
            try await confirmSession()
            throw UpgradeSafetyStatusRefusedError()
        }
    }

    /// Turns a transport refusal into the client's. An operation route also answers
    /// 401 for an attempt that is no longer current, so a 401 that outlasts a new
    /// session is reported there for the journal to confirm. The command route
    /// uses 401 for the session alone.
    package static func reportError(_ error: any Error, isCommand: Bool) -> any Error {
        if error is AgentOperationReportRefusedError {
            return HomebrewRemoteOperationClientError.refused
        }
        if !isCommand, case AgentOperationAuthenticationError.unauthorized = error {
            return HomebrewRemoteOperationClientError.unauthorized
        }
        return error
    }
}

extension HomebrewRemoteOperationComposition {
    /// Shows in the Mac's status that package work waits, and logs when it starts to.
    static func reportWaiting(
        statusStore: BrewMDMDaemonStatusStore,
        logger: any BrewMDMEndpointLogging
    ) -> @Sendable (Bool) -> Void {
        { waiting in
            guard statusStore.recordReportWaiting(waiting), waiting else { return }
            logger.record(.init(component: .daemon, event: .convergenceBlocked, disposition: .reportPending))
        }
    }
}

// The command worker and the telemetry reporter for its offers travel together
// into the production worker assembly.
package struct HomebrewRemoteCommandAssembly: Sendable {
    package let worker: any HomebrewRemoteCommandWorkerRunning
    package let telemetryReporter: @Sendable (CommandOfferV1) async -> Void

    package init(
        worker: any HomebrewRemoteCommandWorkerRunning,
        telemetryReporter: @escaping @Sendable (CommandOfferV1) async -> Void
    ) {
        self.worker = worker
        self.telemetryReporter = telemetryReporter
    }
}
