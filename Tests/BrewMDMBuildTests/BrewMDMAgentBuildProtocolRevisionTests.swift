import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_293533c66d7dd7dfd567f40813a4a0fdfa33bea0
private let productProtocolRevision = "293533c66d7dd7dfd567f40813a4a0fdfa33bea0"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
