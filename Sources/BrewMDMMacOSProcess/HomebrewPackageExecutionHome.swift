import Darwin
import Foundation

// Package execution never inherits the service account's persistent HOME.
// The descriptors remain open through spawn so a pathname replacement cannot
// redirect Homebrew to ambient configuration.
package final class HomebrewPackageExecutionHome: Sendable {
    private let home: IsolatedExecutionHome
    package var path: String { home.path }

    package init(
        parentPath: String = "/private/var/db/brewmdm/package-homes",
        ownerUID: uid_t = geteuid()
    ) throws {
        home = try IsolatedExecutionHome(parentPath: parentPath, ownerUID: ownerUID)
    }

    package func validateImmediatelyBeforeSpawn(ownerUID: uid_t = geteuid()) throws {
        try home.validateImmediatelyBeforeSpawn(ownerUID: ownerUID)
    }
}
