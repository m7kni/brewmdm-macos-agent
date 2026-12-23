import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_750613f8d41bec6b3d9b46e67cb233260fa8bfe8
private let productProtocolRevision = "750613f8d41bec6b3d9b46e67cb233260fa8bfe8"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
