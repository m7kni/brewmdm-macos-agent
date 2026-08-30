import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_16a4bfbc0e54d8081932a259bc69affa76dd8bc7
private let productProtocolRevision = "16a4bfbc0e54d8081932a259bc69affa76dd8bc7"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
