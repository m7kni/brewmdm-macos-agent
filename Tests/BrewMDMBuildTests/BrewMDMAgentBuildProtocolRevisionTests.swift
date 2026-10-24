import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_7e3224ba0713e32e55981de3d0d8649557a0efbe
private let productProtocolRevision = "7e3224ba0713e32e55981de3d0d8649557a0efbe"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
