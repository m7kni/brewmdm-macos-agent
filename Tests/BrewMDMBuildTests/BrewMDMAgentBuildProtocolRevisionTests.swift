import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_7f0642708a1e306bb7ff789448a36340e0367fc6
private let productProtocolRevision = "7f0642708a1e306bb7ff789448a36340e0367fc6"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
