import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_a239468b1312573622142ac72167fb414e876766
private let productProtocolRevision = "a239468b1312573622142ac72167fb414e876766"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
