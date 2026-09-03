import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_179ca164bf0d349014999d57ebfd9fa7d10f0d98
private let productProtocolRevision = "179ca164bf0d349014999d57ebfd9fa7d10f0d98"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
