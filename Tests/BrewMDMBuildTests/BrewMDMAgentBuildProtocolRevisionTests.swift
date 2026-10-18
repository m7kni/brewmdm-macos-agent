import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_c9b7197eae7b3e1a0170df5dd274e1e2744b3537
private let productProtocolRevision = "c9b7197eae7b3e1a0170df5dd274e1e2744b3537"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
