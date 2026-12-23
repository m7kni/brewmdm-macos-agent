import BrewMDMMacOSProcess
import BrewMDMReportingTransport

extension HomebrewRemoteAuthenticatedTransport {
    /// Turns a transport refusal into the client's. An operation route also answers
    /// 401 for an attempt that is no longer current, so a 401 that outlasts a new
    /// session counts as a refusal there. The command route uses 401 for the
    /// session alone.
    package static func reportError(_ error: any Error, isCommand: Bool) -> any Error {
        if error is AgentOperationReportRefusedError {
            return HomebrewRemoteOperationClientError.refused
        }
        if !isCommand, case AgentOperationAuthenticationError.unauthorized = error {
            return HomebrewRemoteOperationClientError.refused
        }
        return error
    }
}
