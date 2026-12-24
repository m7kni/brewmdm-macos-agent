import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMDaemon

extension HomebrewRemoteOperationCompositionTests {
    @Test("repeated scan and upload disagreement backs off without acknowledging the scan")
    func persistentScanMismatch() async throws {
        let probe = PublicationProbe()
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cask = prefix.appendingPathComponent("Caskroom/example-app")
        try FileManager.default.createDirectory(at: cask.appendingPathComponent("2"), withIntermediateDirectories: true)
        let scanner = HomebrewInventoryStableStateScanner(testPrefix: prefix)
        let latch = HomebrewInventoryReportedSignatureLatch()
        let installed = HomebrewInventoryContentV1(
            hashRevision: "test", sourceFormat: "test", formulae: [],
            casks: [.init(
                identity: .init(kind: .cask, tap: "homebrew/cask", token: "example-app"),
                installedVersion: "2", pinned: false, pinnedVersion: nil, autoUpdates: false, outdated: false
            )]
        )
        #expect(try scanner.signature() == HomebrewInventoryStableStateScanner.signature(for: installed))
        // The scan also sees a leftover directory that the upload does not list.
        try FileManager.default.createDirectory(at: cask.appendingPathComponent("1"), withIntermediateDirectories: true)
        #expect(try scanner.signature() != HomebrewInventoryStableStateScanner.signature(for: installed))
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { _ in
                try await probe.report()
                await latch.record(installed, catalogue: [])
                return await latch.consume()
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )
        let monitor = HomebrewInventoryChangeMonitor(
            scanner: scanner, catalogue: HomebrewInventoryPolicyCatalogue { [] }, publisher: publisher
        )
        for expected in [1, 2, 2, 3, 3, 3, 3, 4] {
            await monitor.scanForChanges()
            try #require(await eventually { await !publisher.isPublishing })
            #expect(await probe.reportCount == expected)
        }
        try FileManager.default.createDirectory(at: cask.appendingPathComponent("3"), withIntermediateDirectories: true)
        await monitor.scanForChanges()
        #expect(await eventually { await probe.reportCount == 5 })
    }

    @Test("a failing custom attribute retries alone and backs off until it succeeds")
    func retryOnlyCustomAttribute() async throws {
        let inventory = PublicationProbe()
        let edges = PublicationProbe()
        let attributes = PublicationProbe(failures: [true, true, false])
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { signature in
                try await inventory.report()
                return signature
            },
            dependencyEdgesReport: { try await edges.report() },
            customAttributeReport: { try await attributes.report() },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )
        let monitor = HomebrewInventoryChangeMonitor(scan: { Data([1]) }, publisher: publisher)
        for expected in [1, 2, 2, 3, 3] {
            await monitor.scanForChanges()
            try #require(await eventually { await !publisher.isPublishing })
            #expect(await attributes.reportCount == expected)
            #expect(await inventory.reportCount == 1)
            #expect(await edges.reportCount == 1)
        }
    }
}
