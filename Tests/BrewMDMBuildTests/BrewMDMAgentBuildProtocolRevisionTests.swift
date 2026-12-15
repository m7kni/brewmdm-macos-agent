import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_6c470a1910f5145a0c69e2f6eaf9c54302194f54
private let productProtocolRevision = "6c470a1910f5145a0c69e2f6eaf9c54302194f54"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
