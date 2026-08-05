import BrewMDMDaemon
import BrewMDMInventoryCollector
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMReportingTransport
import CryptoKit
import Darwin
import Foundation

private struct SystemInventoryClock: HomebrewInventoryClock {
    func now() async -> Date { Date() }
}

@main
enum BrewMDMContainmentExecutorMain {
    static func main() async {
        do {
            let presentation = try await execute()
            FileHandle.standardOutput.write(Data(presentation.standardOutput.utf8))
            exit(presentation.exitStatus)
        } catch {
            FileHandle.standardError.write(Data("containment-unavailable\n".utf8))
            exit(EX_UNAVAILABLE)
        }
    }

    private static func execute() async throws -> HomebrewContainmentCommandPresentation {
        guard let agentVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String, !agentVersion.isEmpty else {
            throw ContainmentCompositionError.unavailable
        }
        let policyStore = DarwinAtomicPolicyTrustStore()
        let processRunner = MacOSHomebrewProcessRunner()
        let inventory = HomebrewInventoryCollector(
            runner: processRunner,
            clock: SystemInventoryClock()
        )
        let runner = HomebrewContainmentLocalInvocationRunner(
            policyProvider: HomebrewPolicyEnforcementContextProvider {
                try await PolicyTrustManager(store: policyStore).enforcementContext()
            },
            predictor: MacOSHomebrewDependencyPlanPredictor(),
            stateCollector: HomebrewInventoryAuthoritativeStateCollector {
                try await inventory.collect(agentVersion: agentVersion).content
            },
            executor: MacOSHomebrewFixedOperationExecutor(),
            reportSink: HomebrewContainmentOneShotReportSink { report in
                let bindingStore = DarwinBrewMDMEnrollmentBindingStore()
                let binding = try bindingStore.read()
                let signingKey = try DarwinBrewMDMDaemonDeviceIdentityKeyProvider()
                    .loadOrCreateSigningKey()
                guard Data(SHA256.hash(data: try signingKey.publicKeyX963()))
                    == binding.keyFingerprint,
                      let origin = URL(string: binding.origin),
                      origin.absoluteString == binding.origin
                else {
                    throw ContainmentCompositionError.unavailable
                }
                let credential = try await ProductionBrewMDMDeviceSessionMinter().mint(
                    binding: binding,
                    signingKey: signingKey
                )
                let response = try await URLSessionAgentHTTPTransport(
                    baseOrigin: origin
                ).containment(
                    body: try encodeHomebrewContainmentReportTransportV1(report),
                    credential: credential
                )
                guard response.statusCode == 200 else {
                    throw ContainmentCompositionError.unavailable
                }
                try validateHomebrewContainmentReportReceiptV1(
                    response.body,
                    executionID: report.executionId
                )
            },
            reportLatch: DarwinHomebrewContainmentReportLatch()
        )
        let result = try await runner.run(
            commandArguments: Array(CommandLine.arguments.dropFirst()),
            executionID: UUID()
        )
        return HomebrewContainmentCommandPresentation(
            outcome: result.outcome,
            reportDeliveryPending: result.reportDeliveryPending
        )
    }
}

private enum ContainmentCompositionError: Error {
    case unavailable
}
