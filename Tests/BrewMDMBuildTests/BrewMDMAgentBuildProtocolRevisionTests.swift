import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_b70daaca04874fb0f493227d286cbd7aff6dabf9
private let productProtocolRevision = "b70daaca04874fb0f493227d286cbd7aff6dabf9"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
