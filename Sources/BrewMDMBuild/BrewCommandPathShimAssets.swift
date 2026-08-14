public enum BrewCommandPathShimAssets: Sendable {
    private static let productName =
        BrewMDMAgentBuild.variant.productIdentifierPrefix.split(separator: ".").last.map(String.init)
        ?? BrewMDMAgentBuild.variant.productIdentifierPrefix

    public static let activationPath = "/etc/paths.d/00-\(productName)"
    public static let launcherTemplatePath = "/Library/Application Support/BrewMDM/brew-command-launcher"
    public static let launcherPath = "/opt/\(productName)/bin/brew"
    public static let nativeBrewPath = "/opt/homebrew/bin/brew"
    public static let observerPath = "/Library/Application Support/BrewMDM/brewmdm-command-observer"
    public static let statePath = "/Library/Application Support/BrewMDM/brewmdm-command-path-shim-state.v1"
    public static let observerBundleIdentifier = "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).command-observer"
    public static let stateRecordIdentifier = "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).command-path-shim-state.v1"
    public static let launcherTemplateRelativePath = "Resources/BrewCommandPathShim/brew-command-launcher"
    public static let tombstoneTemplateRelativePath = "Resources/BrewCommandPathShim/brew-command-tombstone"
}
