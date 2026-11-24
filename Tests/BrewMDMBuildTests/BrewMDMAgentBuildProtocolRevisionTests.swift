import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_2e26a989f186d9864895265ca7e572db3bc571f5
private let productProtocolRevision = "2e26a989f186d9864895265ca7e572db3bc571f5"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
