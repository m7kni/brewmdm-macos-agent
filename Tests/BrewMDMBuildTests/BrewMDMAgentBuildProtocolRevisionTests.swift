import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_1693dec1411d049a48e69c55e6d5fc418cb6fba3
private let productProtocolRevision = "1693dec1411d049a48e69c55e6d5fc418cb6fba3"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
