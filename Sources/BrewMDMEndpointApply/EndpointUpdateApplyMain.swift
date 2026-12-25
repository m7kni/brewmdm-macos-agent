import BrewMDMEndpointUpdate
import BrewMDMInventoryCollector
import Darwin
import Foundation

#if BREWMDM_BUILD_VARIANT_TEST
private typealias EndpointUpdateApplySignatureVerifier = EndpointUpdateTestRootSignatureVerifier
#else
private typealias EndpointUpdateApplySignatureVerifier = EndpointUpdateProductionRootSignatureVerifier
#endif

@main
enum EndpointUpdateApplyMain {
    static func main() {
        // Refresh bounded profile metadata for the unprivileged daemon. A
        // collection failure must never suppress the existing update checks.
        do {
            try ConfigurationProfilesSnapshot().refresh()
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("Configuration profile metadata refresh unavailable\n".utf8))
        }
        do {
            let system = DarwinEndpointUpdateApplySystem()
            let outcome = try EndpointUpdateApplyComposition(
                reader: try DarwinEndpointUpdateRootStagedPackageReader(),
                verifier: EndpointUpdateApplySignatureVerifier(),
                assessor: EndpointUpdatePackageAssessor(
                    gatekeeper: DarwinEndpointUpdateGatekeeperAssessor(
                        testDirectory: EndpointUpdateApplyPaths.rootDirectory,
                        expectedOwnerID: 0,
                        expectedGroupID: 0
                    ),
                    metadataReader: EndpointUpdateXARMetadataReader()
                ),
                floorStore: DarwinEndpointUpdateRollbackFloorStore(),
                attempts: DarwinEndpointUpdateApplyAttemptStore(),
                failureStore: try DarwinEndpointUpdateApplyFailureStore(
                    rootWriterForServiceAccount: ()
                ),
                system: system,
                now: currentUnixSeconds
            ).runOnce()
            switch outcome {
            case .retryableFailure:
                exit(EX_TEMPFAIL)
            case .noStagedPackage, .alreadyInstalled, .installed, .failed:
                exit(EXIT_SUCCESS)
            }
        } catch {
            exit(EX_SOFTWARE)
        }
    }

    private static func currentUnixSeconds() -> UInt64 {
        let seconds = Date().timeIntervalSince1970
        return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
    }
}
