import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_acbfaf74c122b0686f076ec86a6ed4b674b26a24
private let productProtocolRevision = "acbfaf74c122b0686f076ec86a6ed4b674b26a24"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
