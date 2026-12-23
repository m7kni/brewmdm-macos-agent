import BrewMDMMacOSProcess
import BrewMDMReportingTransport

extension HomebrewRemoteAuthenticatedTransport {
    /// Polls for an operation offer with the current session, acquiring another
    /// when the server has refused it. Any offer is left for the next cycle.
    func confirmSession() async throws {
        _ = try await authenticatedRequest { transport, credential in
            try await transport.longPollOperationOffer(credential: credential)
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
