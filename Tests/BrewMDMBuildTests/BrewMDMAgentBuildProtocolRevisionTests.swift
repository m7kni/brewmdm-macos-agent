import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_2dcfb282f3658d2d9ebbad4c9bf0a5cb04cdd243
private let productProtocolRevision = "2dcfb282f3658d2d9ebbad4c9bf0a5cb04cdd243"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
