import BrewMDMBuild
import Testing

@Suite("Brew command PATH shim assets")
struct BrewCommandPathShimAssetsTests {
    @Test("uses the selected build prefix only for package-owned identifiers")
    func derivesIdentifiersFromSelectedVariant() {
        let prefix = BrewMDMAgentBuild.variant.productIdentifierPrefix
        #expect(BrewCommandPathShimAssets.observerBundleIdentifier == "\(prefix).command-observer")
        #expect(BrewCommandPathShimAssets.stateRecordIdentifier == "\(prefix).command-path-shim-state.v1")
    }

    @Test("derives the activation filename and prefix from the selected product identifier")
    func derivesActivationPaths() {
        let productName = BrewMDMAgentBuild.variant.productIdentifierPrefix.split(separator: ".").last!
        #expect(BrewCommandPathShimAssets.activationPath == "/etc/paths.d/00-\(productName)")
        #expect(BrewCommandPathShimAssets.launcherPath == "/opt/\(productName)/bin/brew")
        #expect(BrewCommandPathShimAssets.nativeBrewPath == "/opt/homebrew/bin/brew")
        #expect(BrewCommandPathShimAssets.observerPath == "/Library/Application Support/BrewMDM/brewmdm-command-observer")
    }
}
