import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_ee075a2b2a23df710dc88ac3f4813a5033c02d8d
private let productProtocolRevision = "ee075a2b2a23df710dc88ac3f4813a5033c02d8d"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
