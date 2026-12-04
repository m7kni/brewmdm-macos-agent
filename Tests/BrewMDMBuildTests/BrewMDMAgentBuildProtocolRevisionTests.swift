import BrewMDMBuild
import Testing

#if BREWMDM_PROTOCOL_REVISION_44db846e32df295fe9c052e5454b4b0de98fc993
private let productProtocolRevision = "44db846e32df295fe9c052e5454b4b0de98fc993"
#else
#error("A product protocol revision must be selected by Package.swift")
#endif

@Test("product protocol revision equals the selected agent-core release")
func productProtocolRevisionEqualsAgentCore() {
    #expect(productProtocolRevision == BrewMDMAgentBuild.compiledProtocolRevision)
}
