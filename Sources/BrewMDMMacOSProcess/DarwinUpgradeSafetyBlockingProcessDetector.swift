import AppKit

package struct DarwinUpgradeSafetyBlockingProcessDetector:
    UpgradeSafetyBlockingProcessDetecting
{
    package init() {}

    package init(executablePaths _: @escaping @Sendable () -> [String]?) {}

    package func runningBundleIdentifiers(
        _ identifiers: [String]
    ) throws -> [String] {
        guard Set(identifiers).count == identifiers.count else {
            throw UpgradeSafetyDeferralError.invalidPolicy
        }
        return identifiers.filter { identifier in
            !NSRunningApplication.runningApplications(
                withBundleIdentifier: identifier
            ).isEmpty
        }.sorted()
    }
}
