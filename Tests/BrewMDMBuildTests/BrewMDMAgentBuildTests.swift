import BrewMDMBuild
import Foundation
import Testing

@Suite("compile-time agent build variant")
struct BrewMDMAgentBuildTests {
    @Test("maps each variant to its closed root eligibility and product identifiers")
    func closedMappings() {
        #expect(BrewMDMAgentBuildVariant.allCases == [.test, .production])
        #expect(BrewMDMAgentBuildVariant.test.rootEligibility == "test-only")
        #expect(BrewMDMAgentBuildVariant.production.rootEligibility == "production")
        #expect(BrewMDMAgentBuildVariant.test.endpointUpdateVariant == .test)
        #expect(BrewMDMAgentBuildVariant.production.endpointUpdateVariant == .production)
        #expect(BrewMDMAgentBuildVariant.test.productIdentifierPrefix == "uk.brewmdm")
        #expect(BrewMDMAgentBuildVariant.production.productIdentifierPrefix == "app.brewmdm")
        #expect(BrewMDMAgentBuildVariant.test.installerPackageIdentifier == "uk.brewmdm.agent.test")
        #expect(BrewMDMAgentBuildVariant.production.installerPackageIdentifier == "app.brewmdm.agent.production")
        #expect(BrewMDMAgentBuildVariant.test.packageVersion(baseVersion: "1.2.3") == "1.2.3-test")
        #expect(BrewMDMAgentBuildVariant.production.packageVersion(baseVersion: "1.2.3") == "1.2.3-production")
    }

    @Test("selects exactly one compile-time variant")
    func selectedVariant() {
        let configuredVariant = ProcessInfo.processInfo.environment["BREWMDM_BUILD_VARIANT"]
            ?? BrewMDMAgentBuildVariant.production.rawValue
        #expect(BrewMDMAgentBuild.variant.rawValue == configuredVariant)
    }
}
