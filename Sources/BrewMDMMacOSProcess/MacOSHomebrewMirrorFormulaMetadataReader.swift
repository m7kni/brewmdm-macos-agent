import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation

/// Reads one formula's `brew info --json=v2` metadata as the service account,
/// confined to the exact mirror boundary an offer was checked against. The
/// runner refuses to spawn when the retained assignment resolves to any other
/// boundary, so the metadata is the copy Homebrew's later install reads from
/// the same assignment-scoped cache.
package struct MacOSHomebrewMirrorFormulaMetadataReader: HomebrewMirrorFormulaMetadataReading {
    private let runner: MacOSHomebrewProcessRunner

    package init() {
        runner = MacOSHomebrewProcessRunner()
    }

    init(runner: MacOSHomebrewProcessRunner) {
        self.runner = runner
    }

    package func formulaMetadata(
        for target: HomebrewPackageReferenceV1,
        under boundary: HomebrewMirrorNetworkBoundary
    ) async throws -> Data {
        guard target.kind == .formula,
              (try? canonicalizeHomebrewPackageReferencesV1([target])) == [target]
        else { throw MacOSHomebrewProcessError.launchFailed }
        return try await runner.execute(
            specification: HomebrewProcessSpecification(command: .formulaMetadata([target.identity])),
            expectedBoundary: .mirror(boundary)
        )
    }
}
