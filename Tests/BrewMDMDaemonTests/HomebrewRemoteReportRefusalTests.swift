import BrewMDMLogging
import BrewMDMXPC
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

    @Test("a waiting report shows in the Mac's status and is logged once")
    func waitingReportShowsInStatus() {
        let store = BrewMDMDaemonStatusStore(
            operationProjection: { nil }, upgradeDeferralProjection: { [] })
        let logger = EndpointLogRecorder()
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        let reportWaiting = HomebrewRemoteOperationComposition.reportWaiting(
            statusStore: store, logger: logger)

        reportWaiting(true)
        reportWaiting(true)

        #expect(store.daemonStatus().state == .enrolledNotConverging)
        #expect(store.daemonStatus().blockingReason == .reportDeliveryWaiting)
        #expect(logger.records.map(\.disposition) == [.reportPending])

        reportWaiting(false)

        #expect(store.daemonStatus().state == .enrolled)
        #expect(logger.records.count == 1)
    }

    @Test("a transport fault is passed on unchanged")
    func transportFaultIsNotARefusal() {
        let mapped = HomebrewRemoteAuthenticatedTransport.reportError(
            AgentHTTPTransportError.transportFailed, isCommand: false)

        #expect(mapped as? AgentHTTPTransportError == .transportFailed)
    }
}
