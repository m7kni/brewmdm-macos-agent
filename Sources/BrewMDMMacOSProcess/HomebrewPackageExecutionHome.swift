import Darwin
import Foundation

// Package execution never inherits the service account's persistent HOME.
// The descriptors remain open through spawn so a pathname replacement cannot
// redirect Homebrew to ambient configuration.
package final class HomebrewPackageExecutionHome: Sendable {
    private let home: IsolatedExecutionHome
    package var path: String { home.path }

    /// `trustedTaps` are the managed taps this one child may load. They become
    /// the only file in its home; without any the home starts empty.
    package init(
        parentPath: String = "/private/var/db/brewmdm/package-homes",
        ownerUID: uid_t = geteuid(),
        trustedTaps: [String] = []
    ) throws {
        home = try IsolatedExecutionHome(
            parentPath: parentPath, ownerUID: ownerUID,
            trustStore: trustedTaps.isEmpty ? nil : JSONSerialization.data(
                withJSONObject: ["trustedtaps": trustedTaps], options: [.sortedKeys, .withoutEscapingSlashes]
            )
        )
    }

    package func validateImmediatelyBeforeSpawn(ownerUID: uid_t = geteuid()) throws {
        try home.validateImmediatelyBeforeSpawn(ownerUID: ownerUID)
    }
}
