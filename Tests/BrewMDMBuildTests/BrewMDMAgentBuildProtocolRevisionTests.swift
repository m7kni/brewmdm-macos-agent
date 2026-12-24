import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_c71835d229328ad11190fb59c6d3357ab421eaae
private let productProtocolRevision = "c71835d229328ad11190fb59c6d3357ab421eaae"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
