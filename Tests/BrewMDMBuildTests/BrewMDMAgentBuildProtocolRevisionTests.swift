import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_2c229e277424f75802a684d62b80cc93edaac518
private let productProtocolRevision = "2c229e277424f75802a684d62b80cc93edaac518"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
