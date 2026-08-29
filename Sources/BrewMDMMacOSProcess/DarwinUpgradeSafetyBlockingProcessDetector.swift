import AppKit
import Foundation

/// Process observation only. This type never receives a PID and has no
/// termination, launch, or privilege capability.
package struct DarwinUpgradeSafetyBlockingProcessDetector:
    UpgradeSafetyBlockingProcessDetecting
{
    package init() {}

    package func runningBundleIdentifiers(
        _ identifiers: [String]
    ) throws -> [String] {
        let configured = Set(identifiers)
        guard configured.count == identifiers.count else {
            throw UpgradeSafetyDeferralError.invalidPolicy
        }
        return identifiers.filter { identifier in
            !NSRunningApplication.runningApplications(
                withBundleIdentifier: identifier
            ).isEmpty
        }.sorted()
    }
}
