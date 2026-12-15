import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_e4440297984b512b4e0edcfd80eab874d36800da
private let productProtocolRevision = "e4440297984b512b4e0edcfd80eab874d36800da"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
