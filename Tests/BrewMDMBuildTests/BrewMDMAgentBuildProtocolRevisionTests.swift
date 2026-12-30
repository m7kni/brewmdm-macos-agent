import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_b9b5e71852eac5a5b0fa29e8ea2bd36944585dd0
private let productProtocolRevision = "b9b5e71852eac5a5b0fa29e8ea2bd36944585dd0"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
