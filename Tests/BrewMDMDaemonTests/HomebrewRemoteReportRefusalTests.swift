import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMMacOSProcess
@testable import BrewMDMReportingTransport

@Suite("which report answers count as a refusal")
struct HomebrewRemoteReportRefusalTests {
    @Test("a judged report is refused on every route")
    func judgedReportIsRefused() {
        for isCommand in [true, false] {
            let mapped = HomebrewRemoteAuthenticatedTransport.reportError(
                AgentOperationReportRefusedError.refused, isCommand: isCommand)
            #expect(mapped as? HomebrewRemoteOperationClientError == .refused)
        }
    }

    @Test("a lasting 401 is kept apart on operation routes and is a session fault for commands")
    func unauthorizedDependsOnTheRoute() {
        let operation = HomebrewRemoteAuthenticatedTransport.reportError(
            AgentOperationAuthenticationError.unauthorized, isCommand: false)
        let command = HomebrewRemoteAuthenticatedTransport.reportError(
            AgentOperationAuthenticationError.unauthorized, isCommand: true)

        #expect(operation as? HomebrewRemoteOperationClientError == .unauthorized)
        #expect(command as? AgentOperationAuthenticationError == .unauthorized)
    }

    @Test("a transport fault is passed on unchanged")
    func transportFaultIsNotARefusal() {
        let mapped = HomebrewRemoteAuthenticatedTransport.reportError(
            AgentHTTPTransportError.transportFailed, isCommand: false)

        #expect(mapped as? AgentHTTPTransportError == .transportFailed)
    }
}
