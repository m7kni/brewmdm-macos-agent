import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_747a909139a4a16c75170f43f66e1b7cbf2937f0
private let productProtocolRevision = "747a909139a4a16c75170f43f66e1b7cbf2937f0"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
