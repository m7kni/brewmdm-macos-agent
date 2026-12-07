import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_bc278f90c630028834b00bf731aa9094d94c57a1
private let productProtocolRevision = "bc278f90c630028834b00bf731aa9094d94c57a1"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
