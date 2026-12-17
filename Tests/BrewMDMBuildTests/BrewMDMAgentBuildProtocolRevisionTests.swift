import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_6b5b9a17a3e9b655142e6eaa36c2ba1dd17df614
private let productProtocolRevision = "6b5b9a17a3e9b655142e6eaa36c2ba1dd17df614"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
