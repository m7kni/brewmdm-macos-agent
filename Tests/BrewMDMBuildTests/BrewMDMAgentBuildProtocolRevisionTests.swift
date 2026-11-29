import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_fec9408d5dad346997433a7f037a37396448dfda
private let productProtocolRevision = "fec9408d5dad346997433a7f037a37396448dfda"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
