import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_2f0255e59c8fc815e8367a00b00d006800b1e383
private let productProtocolRevision = "2f0255e59c8fc815e8367a00b00d006800b1e383"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
