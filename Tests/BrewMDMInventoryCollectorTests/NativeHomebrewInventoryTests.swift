import BrewMDMInventoryCollector
import BrewMDMMacOSProcess
import BrewMDMProtocol
import Foundation
import XCTest

final class NativeHomebrewInventoryTests: XCTestCase {
    func testNativeHomebrewInventoryCollection() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BREWMDM_RUN_NATIVE_HOMEBREW_TEST"] == "1",
            "native Homebrew validation is opt-in"
        )

        let collector = HomebrewInventoryCollector(
            runner: MacOSHomebrewProcessRunner(),
            clock: NativeValidationClock()
        )
        let snapshot = try await collector.collect(agentVersion: "native-validation")

        XCTAssertNoThrow(try HomebrewInventoryConformance.verify(snapshot))
        XCTAssertLessThanOrEqual(
            snapshot.content.formulae.count + snapshot.content.casks.count,
            HomebrewInventoryLimits.maximumPackageRecords
        )
        print(
            "BREWMDM_NATIVE_INVENTORY "
                + "formulae=\(snapshot.content.formulae.count) "
                + "casks=\(snapshot.content.casks.count) "
                + "content_hash=\(snapshot.contentHash)"
        )
    }
}

private struct NativeValidationClock: HomebrewInventoryClock {
    func now() async -> Date {
        Date()
    }
}
