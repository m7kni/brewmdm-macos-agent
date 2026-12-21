import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_ef34c1e763b89b575e2642eae691987011974513
private let productProtocolRevision = "ef34c1e763b89b575e2642eae691987011974513"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
