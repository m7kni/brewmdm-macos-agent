import BrewMDMPolicy
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon

@Suite("Inventory after a policy change")
struct HomebrewInventoryPolicyCatalogueTests {
    @Test("a policy that arrives after the first inventory publishes its catalogue once")
    func awaitedPolicyRepublishesOnce() async {
        let mac = InventoryMac()
        await mac.monitor.publishStartupInventory()
        #expect(await mac.published([[]]))
        await mac.monitor.scanForChanges()
        #expect(await mac.staysAt([[]]))

        mac.policy.withLock { $0 = ["homebrew/core/curl"] }
        await mac.monitor.scanForChanges()
        #expect(await mac.published([[], ["homebrew/core/curl"]]))
        // No package changed and no later policy changed the catalogue.
        for _ in 0 ..< 3 { await mac.monitor.scanForChanges() }
        #expect(await mac.staysAt([[], ["homebrew/core/curl"]]))

        mac.policy.withLock { $0 = ["homebrew/core/curl", "homebrew/core/git"] }
        await mac.monitor.scanForChanges()
        #expect(await mac.published([
            [], ["homebrew/core/curl"], ["homebrew/core/curl", "homebrew/core/git"],
        ]))
    }

    @Test("a policy that cannot be read for a moment does not empty the catalogue")
    func unreadablePolicyKeepsTheCatalogue() async {
        let mac = InventoryMac()
        mac.policy.withLock { $0 = ["homebrew/core/curl"] }
        await mac.monitor.publishStartupInventory()
        #expect(await mac.published([["homebrew/core/curl"]]))

        mac.policy.withLock { $0 = nil }
        #expect(await mac.catalogue.identities() == ["homebrew/core/curl"])
        await mac.monitor.scanForChanges()
        #expect(await mac.staysAt([["homebrew/core/curl"]]))
    }
}

/// A Mac with no packages, wired as the daemon wires its inventory. `policy` is
/// nil while no policy can be read.
private struct InventoryMac {
    let policy: SharedValue<[String]?>
    let catalogue: HomebrewInventoryPolicyCatalogue
    let monitor: HomebrewInventoryChangeMonitor
    private let reports: SharedValue<[[String]]>

    init() {
        let policy = SharedValue<[String]?>(nil)
        let reports = SharedValue<[[String]]>([])
        let latch = HomebrewInventoryReportedSignatureLatch()
        let catalogue = HomebrewInventoryPolicyCatalogue {
            guard let identities = policy.withLock({ $0 }) else {
                throw PolicyTrustManagerError.stateUnavailable
            }
            return identities
        }
        self.policy = policy
        self.reports = reports
        self.catalogue = catalogue
        monitor = HomebrewInventoryChangeMonitor(
            scanner: HomebrewInventoryStableStateScanner(testPrefix: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)),
            catalogue: catalogue,
            publisher: HomebrewInventoryPublicationPublisher(
                report: { _ in
                    let identities = await catalogue.identities()
                    await latch.record(
                        .init(hashRevision: "test", sourceFormat: "test", formulae: [], casks: []),
                        catalogue: identities
                    )
                    reports.withLock { $0.append(identities) }
                    return await latch.consume()
                },
                statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
                now: { 123 }
            )
        )
    }

    func published(_ expected: [[String]]) async -> Bool {
        for _ in 0 ..< 1_000 {
            if reports.withLock({ $0 }) == expected { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    func staysAt(_ expected: [[String]]) async -> Bool {
        try? await Task.sleep(for: .milliseconds(75))
        return reports.withLock { $0 } == expected
    }
}

private final class SharedValue<Value: Sendable>: Sendable {
    private let value: Mutex<Value>

    init(_ value: Value) { self.value = Mutex(value) }

    func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
        value.withLock { body(&$0) }
    }
}
