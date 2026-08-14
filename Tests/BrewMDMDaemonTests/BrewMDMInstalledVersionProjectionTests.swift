import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon installed-version companion projection")
struct BrewMDMInstalledVersionProjectionTests {
    @Test("projects every valid installed version")
    func projectsCompleteInventory() {
        let content = HomebrewInventoryContentV1(
            hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
            sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
            formulae: [formula(token: "utility", versions: ["1.0", "2.0"])],
            casks: [cask(token: "desktop-app", version: "3.0")]
        )

        let projection = brewMDMDaemonInstalledVersionProjection(content)

        #expect(projection?.map(\.version) == ["1.0", "2.0", "3.0"])
    }

    @Test("declines the whole companion projection when the combined inventory exceeds its bound")
    func rejectsOversizedProjectionWithoutPartialResults() {
        let fullBatches = Int(HomebrewInventoryLimits.maximumInstalledVersionRecords) / 128
        let remainder = Int(HomebrewInventoryLimits.maximumInstalledVersionRecords) % 128
        let formulae = (0..<fullBatches).map { index in
            formula(
                token: "formula-\(index)",
                versions: (0..<128).map { String(format: "1.%03d", $0) }
            )
        } + [formula(
            token: "formula-remainder",
            versions: (0..<remainder).map { String(format: "1.%03d", $0) }
        )]
        let content = HomebrewInventoryContentV1(
            hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
            sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
            formulae: formulae,
            casks: [cask(token: "one-too-many", version: "1.0")]
        )

        #expect(brewMDMDaemonInstalledVersionProjection(content) == nil)
    }

    @Test("declines the whole companion projection when one version exceeds its byte bound")
    func rejectsInvalidVersionWithoutPartialResults() {
        let content = HomebrewInventoryContentV1(
            hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
            sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
            formulae: [formula(
                token: "utility",
                versions: ["1.0", String(repeating: "x", count: 257)]
            )],
            casks: []
        )

        #expect(brewMDMDaemonInstalledVersionProjection(content) == nil)
    }

    private func formula(
        token: String,
        versions: [String]
    ) -> HomebrewInventoryFormulaV1 {
        HomebrewInventoryFormulaV1(
            identity: HomebrewInventoryIdentityV1(
                kind: .formula,
                tap: "homebrew/core",
                token: token
            ),
            installed: versions.map {
                HomebrewInventoryInstalledVersionV1(
                    version: $0,
                    installedOnRequest: true
                )
            },
            linkedVersion: versions.last,
            kegOnly: false,
            pinned: false,
            outdated: false
        )
    }

    private func cask(token: String, version: String) -> HomebrewInventoryCaskV1 {
        HomebrewInventoryCaskV1(
            identity: HomebrewInventoryIdentityV1(
                kind: .cask,
                tap: "homebrew/cask",
                token: token
            ),
            installedVersion: version,
            pinned: false,
            pinnedVersion: nil,
            autoUpdates: nil,
            outdated: false
        )
    }
}
