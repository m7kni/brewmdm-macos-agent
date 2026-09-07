import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_0cd98badb7c5bf46b7135a02842d155319470bca
private let productProtocolRevision = "0cd98badb7c5bf46b7135a02842d155319470bca"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
