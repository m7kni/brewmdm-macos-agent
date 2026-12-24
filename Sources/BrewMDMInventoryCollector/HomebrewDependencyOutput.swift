import BrewMDMProtocol
import Foundation

/// Reads the output of the two forms of `brew deps --direct --full-name`. Every
/// name it returns carries its tap.
enum HomebrewDependencyOutput {
    /// How many formulae one command names. A local bound, well inside the
    /// system's argument limit and the command's own timeout.
    static let formulaePerCommand = 256

    static func batches(of formulae: [String]) -> [[String]] {
        stride(from: 0, to: formulae.count, by: formulaePerCommand).map {
            Array(formulae[$0 ..< min($0 + formulaePerCommand, formulae.count)])
        }
    }

    /// One formula's dependencies, one on each line.
    static func single(_ output: HomebrewCommandOutput) throws -> [String] {
        try unique(lines(output).map(qualifiedName))
    }

    /// `--for-each` prints "formula: dependency dependency" on each line. It
    /// neither sorts by the printed name nor removes repeats, which the
    /// one-formula form does, so both are done here.
    static func grouped(_ output: HomebrewCommandOutput) throws -> [String: [String]] {
        var dependencies: [String: [String]] = [:]
        for line in try lines(output) {
            guard let colon = line.firstIndex(of: ":") else {
                throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput
            }
            let formula = try qualifiedName(line[..<colon])
            let printed = Set(line[line.index(after: colon)...].split(separator: " "))
                .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            guard dependencies.updateValue(try unique(printed.map(qualifiedName)), forKey: formula) == nil else {
                throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput
            }
        }
        return dependencies
    }

    private static func lines(_ output: HomebrewCommandOutput) throws -> [Substring] {
        guard let text = String(data: output.stdout, encoding: .utf8) else {
            throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput
        }
        return text.split(whereSeparator: \.isNewline)
    }

    private static func unique(_ names: [String]) throws -> [String] {
        guard Set(names).count == names.count else { throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput }
        return names
    }

    private static func qualifiedName(_ printed: Substring) throws -> String {
        if printed.utf8.contains(0x2F) {
            let parts = printed.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }) else {
                throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput
            }
            return String(printed)
        }
        // Homebrew's --full-name omits the tap for core formulae.
        let name = "homebrew/core/\(printed)"
        let reference = HomebrewPackageReferenceV1(kind: .formula, identity: name)
        guard (try? canonicalizeHomebrewPackageReferencesV1([reference])) != nil else {
            throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput
        }
        return name
    }
}
