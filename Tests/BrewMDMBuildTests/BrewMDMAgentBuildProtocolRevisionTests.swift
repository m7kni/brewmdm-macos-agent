import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_11ca2d8c9252a1fa377504d18c7eb718a8307efc
private let productProtocolRevision = "11ca2d8c9252a1fa377504d18c7eb718a8307efc"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
