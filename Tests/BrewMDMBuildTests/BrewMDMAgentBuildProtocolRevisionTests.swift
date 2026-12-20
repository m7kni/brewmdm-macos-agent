import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_b9f9628880ecf8cb997ad946cd8c864b3a9194be
private let productProtocolRevision = "b9f9628880ecf8cb997ad946cd8c864b3a9194be"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
