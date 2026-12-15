import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_d6c86a1a2211c8a4ffe288b7413c49ee843cdd55
private let productProtocolRevision = "d6c86a1a2211c8a4ffe288b7413c49ee843cdd55"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
