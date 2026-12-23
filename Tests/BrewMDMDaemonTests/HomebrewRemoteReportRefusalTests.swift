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

    @Test("a 401 about one report is a refusal only once a new session is answered",
          arguments: [false, true])
    func confirmsSessionBeforeRefusing(answered: Bool) async {
        let error = await #expect(throws: (any Error).self) {
            let _: Int = try await HomebrewRemoteAuthenticatedTransport.confirmingRefusal(
                { throw AgentOperationAuthenticationError.unauthorized },
                confirmSession: {
                    if !answered { throw AgentHTTPTransportError.transportFailed }
                }
            )
        }

        #expect((error is UpgradeSafetyStatusRefusedError) == answered)
        #expect((error as? AgentHTTPTransportError == .transportFailed) == !answered)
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
