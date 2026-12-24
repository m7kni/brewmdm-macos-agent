import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_6db5c3cda055ebb513e7e8233df8672ff34fd1dc
private let productProtocolRevision = "6db5c3cda055ebb513e7e8233df8672ff34fd1dc"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
