import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_c2b189e0bfdf7d9f129c481adb8aec3bf866f651
private let productProtocolRevision = "c2b189e0bfdf7d9f129c481adb8aec3bf866f651"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
