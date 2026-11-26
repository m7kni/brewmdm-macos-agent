import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_5d115c5d38a3296ca2517bf48610fb8021d3cded
private let productProtocolRevision = "5d115c5d38a3296ca2517bf48610fb8021d3cded"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
