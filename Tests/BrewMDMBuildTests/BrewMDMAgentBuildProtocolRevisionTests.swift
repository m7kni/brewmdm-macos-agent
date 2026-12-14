import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_81f40a1f4ff30d1c20d289c28e589ba286bf83df
private let productProtocolRevision = "81f40a1f4ff30d1c20d289c28e589ba286bf83df"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
