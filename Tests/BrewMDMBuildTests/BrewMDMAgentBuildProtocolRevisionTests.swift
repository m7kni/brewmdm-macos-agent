import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_e859b8c0dbb0f004729634142920c3667a4463ed
private let productProtocolRevision = "e859b8c0dbb0f004729634142920c3667a4463ed"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
