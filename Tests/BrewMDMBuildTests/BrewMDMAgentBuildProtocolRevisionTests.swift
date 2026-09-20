import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_6155a6dd3406dcb3832d2cc98d22af4968bdf074
private let productProtocolRevision = "6155a6dd3406dcb3832d2cc98d22af4968bdf074"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
