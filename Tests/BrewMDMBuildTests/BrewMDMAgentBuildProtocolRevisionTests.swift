import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_1b8999df67e7f45f3a2b829b042a6509a9a9949d
private let productProtocolRevision = "1b8999df67e7f45f3a2b829b042a6509a9a9949d"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
