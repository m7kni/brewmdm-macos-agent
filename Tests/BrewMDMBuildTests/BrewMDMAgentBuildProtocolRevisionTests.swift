import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_1ebd010f4dcbdf7c62d74f1de740ebe410d4d77d
private let productProtocolRevision = "1ebd010f4dcbdf7c62d74f1de740ebe410d4d77d"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
