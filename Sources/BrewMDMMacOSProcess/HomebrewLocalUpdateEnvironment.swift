import BrewMDMPolicy
import BrewMDMProtocol

/// The service account a forwarded `brew update` runs as. Production derives
/// it from the process account; no request supplies it.
package struct HomebrewLocalUpdateServiceAccount: Sendable {
    package let name: String
    package let homeDirectory: String

    package init(name: String, homeDirectory: String) {
        self.name = name
        self.homeDirectory = homeDirectory
    }
}

/// The verified policy's explicit deny lists in the form native Homebrew reads
/// from `HOMEBREW_FORBIDDEN_FORMULAE` and `HOMEBREW_FORBIDDEN_CASKS` (owner
/// ruling on macos-agent #440, 2026-12-08), so a formula or cask migration
/// that `brew update` performs refuses a denied package before it installs.
/// Allow-list admission cannot be expressed this way; the update runner checks
/// every package that appears afterwards against the full verified policy.
package struct HomebrewLocalUpdateDenyProjection: Equatable, Sendable {
    package let formulae: String
    package let casks: String

    /// Nil when any identity is not canonical: the projection never guesses.
    package init?(prohibitedFormulae: [String], prohibitedCasks: [String]) {
        let references = prohibitedFormulae.map { HomebrewPackageReferenceV1(kind: .formula, identity: $0) }
            + prohibitedCasks.map { HomebrewPackageReferenceV1(kind: .cask, identity: $0) }
        guard let canonical = try? canonicalizeHomebrewPackageReferencesV1(references) else { return nil }
        var formulae = Set<String>()
        var casks = Set<String>()
        for reference in canonical {
            // Homebrew compares each listed token with a package's name or
            // full name; in the core taps the full name is the bare token.
            switch reference.kind {
            case .formula:
                formulae.insert(Self.nativeName(reference.identity, in: "homebrew/core/"))
            case .cask:
                casks.insert(Self.nativeName(reference.identity, in: "homebrew/cask/"))
            }
        }
        self.formulae = formulae.sorted().joined(separator: " ")
        self.casks = casks.sorted().joined(separator: " ")
    }

    private static func nativeName(_ identity: String, in corePrefix: String) -> String {
        identity.hasPrefix(corePrefix) ? String(identity.dropFirst(corePrefix.count)) : identity
    }
}

/// Runs native `brew update` with fixed argv as the service account. Only the
/// local update runner calls it, under the containment invocation lease.
package protocol HomebrewLocalUpdateRunning: Sendable {
    func runLocalUpdate(deny: HomebrewLocalUpdateDenyProjection, launchGuard: PolicyLaunchGuard?) async throws
}
