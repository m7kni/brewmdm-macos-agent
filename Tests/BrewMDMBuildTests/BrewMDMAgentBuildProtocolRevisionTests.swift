import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_2041b36670ad687aa13ce456cf66535d05a880c5
private let productProtocolRevision = "2041b36670ad687aa13ce456cf66535d05a880c5"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
