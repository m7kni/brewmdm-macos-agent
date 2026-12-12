import BrewMDMProtocol
import Foundation

@testable import BrewMDMMacOSProcess

/// `brew info --json=v2 --formula <identity>` output for one formula, in the
/// shape Homebrew writes it: Library/Homebrew/cmd/info.rb puts
/// `Formula#to_hash` under `formulae` beside an empty `casks`, and
/// `Formula#bottle_hash` (Library/Homebrew/formula.rb) writes each bottle tag
/// under `bottle.stable.files` with its cellar, URL and SHA-256. Members the
/// agent does not read are kept so the decoder is exercised against the
/// whole record, not only the fields it uses.
enum HomebrewFormulaMetadataFixture {
    static func json(tap: String = "homebrew/core", name: String = "wget", bottles: [String: String]) throws -> Data {
        let rootURL = "https://ghcr.io/v2/" + tap
        var files: [String: Any] = [:]
        for (tag, sha256) in bottles {
            files[tag] = [
                "cellar": tag == "all" ? ":any_skip_relocation" : "/opt/homebrew/Cellar",
                "url": rootURL + "/" + name + "/blobs/sha256:" + sha256,
                "sha256": sha256,
            ]
        }
        let formula: [String: Any] = [
            "name": name,
            "full_name": tap == "homebrew/core" ? name : tap + "/" + name,
            "tap": tap,
            "oldnames": [String](),
            "aliases": [String](),
            "desc": "Internet file retriever",
            "license": "GPL-3.0-or-later",
            "homepage": "https://www.gnu.org/software/wget/",
            "versions": ["stable": "1.25.0", "head": NSNull(), "bottle": !bottles.isEmpty] as [String: Any],
            "revision": 0,
            "version_scheme": 0,
            "bottle": bottles.isEmpty ? [String: Any]() : [
                "stable": ["rebuild": 0, "root_url": rootURL, "files": files] as [String: Any],
            ] as [String: Any],
            "keg_only": false,
            "dependencies": ["libidn2", "openssl@3"],
            "installed": [Any](),
            "deprecated": false,
            "disabled": false,
        ]
        return try JSONSerialization.data(
            withJSONObject: ["formulae": [formula], "casks": [Any]()],
            options: [.sortedKeys]
        )
    }
}

/// Answers every metadata read with fixed bytes or an error, and records the
/// target and boundary of each read.
actor RecordingFormulaMetadataReader: HomebrewMirrorFormulaMetadataReading {
    struct Unanswered: Error {}
    private let answer: Result<Data, Error>
    private(set) var targets: [HomebrewPackageReferenceV1] = []
    private(set) var boundaries: [HomebrewMirrorNetworkBoundary] = []

    init(answer: Result<Data, Error>) {
        self.answer = answer
    }

    init(bottles: [String: String]) throws {
        answer = .success(try HomebrewFormulaMetadataFixture.json(bottles: bottles))
    }

    func formulaMetadata(
        for target: HomebrewPackageReferenceV1,
        under boundary: HomebrewMirrorNetworkBoundary
    ) throws -> Data {
        targets.append(target)
        boundaries.append(boundary)
        return try answer.get()
    }
}
