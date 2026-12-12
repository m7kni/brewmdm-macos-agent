import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_5925e5bd08d0b8e6e90acc788f568a1e70817c83
private let productProtocolRevision = "5925e5bd08d0b8e6e90acc788f568a1e70817c83"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
