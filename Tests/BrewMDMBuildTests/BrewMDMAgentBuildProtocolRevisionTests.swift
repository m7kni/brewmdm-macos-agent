import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_794fe759eb07a2cc95514a7c29c696aec84e4652
private let productProtocolRevision = "794fe759eb07a2cc95514a7c29c696aec84e4652"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
