import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_fb02875712bb58b165446bb5e14aa5cd4dfc6361
private let productProtocolRevision = "fb02875712bb58b165446bb5e14aa5cd4dfc6361"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
