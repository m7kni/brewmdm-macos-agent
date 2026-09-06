import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_4c95f03b24c5d4a18aac28151d95c412ef6b5d4b
private let productProtocolRevision = "4c95f03b24c5d4a18aac28151d95c412ef6b5d4b"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
