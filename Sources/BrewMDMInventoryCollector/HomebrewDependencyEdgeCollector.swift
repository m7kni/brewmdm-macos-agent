import BrewMDMProtocol
import Foundation

public enum HomebrewDependencyEdgeCollectorError: Error, Equatable, Sendable { case tooManyPackages, commandFailed, invalidDependencyOutput, invalidReport }

/// Records declared and actually-installed dependencies as two independent families.
public struct HomebrewDependencyEdgeCollector: Sendable {
    private let runner: any HomebrewDependencyCommandRunning
    private let clock: any HomebrewInventoryClock
    public init(runner: any HomebrewDependencyCommandRunning, clock: any HomebrewInventoryClock) { self.runner = runner; self.clock = clock }

    public func collect(formulae: [HomebrewFormulaIdentityV1]) async throws -> HomebrewDependencyEdgesV1 {
        guard UInt64(formulae.count) <= HomebrewDependencyEdgesLimitsV1.maximumPackageRecords else { throw HomebrewDependencyEdgeCollectorError.tooManyPackages }
        var packages: [HomebrewDependencyPackageV1] = []
        for formula in formulae {
            let name = formula.tap.map { "\($0)/\(formula.token)" } ?? formula.token
            let declared: [HomebrewFormulaIdentityV1]
            let installed: [HomebrewFormulaIdentityV1]
            do {
                declared = try dependencies(from: try await runner.dependencies(for: name, observation: .declared).stdout)
                installed = try dependencies(from: try await runner.dependencies(for: name, observation: .installed).stdout)
            } catch let error as HomebrewDependencyEdgeCollectorError { throw error
            } catch { throw HomebrewDependencyEdgeCollectorError.commandFailed }
            guard UInt64(declared.count) <= HomebrewDependencyEdgesLimitsV1.maximumEdgesPerPackage,
                  UInt64(installed.count) <= HomebrewDependencyEdgesLimitsV1.maximumEdgesPerPackage
            else { throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput }
            packages.append(try package(identity: formula, declared: declared, installed: installed))
        }
        do {
            let report = try decode(HomebrewDependencyEdgesV1.self, object: [
                "hashRevision": "brewmdm.homebrew-dependency-edges/v1", "collectedAt": timestamp(await clock.now()),
                "packages": try value(packages),
            ])
            _ = try HomebrewDependencyEdgesProtocolV1.decode(JSONEncoder().encode(report))
            return report
        } catch { throw HomebrewDependencyEdgeCollectorError.invalidReport }
    }

    public func collect(inventoryFormulae: [HomebrewInventoryFormulaV1]) async throws -> HomebrewDependencyEdgesV1 {
        let formulae = try inventoryFormulae.map { formula in
            try decode(HomebrewFormulaIdentityV1.self, object: [
                "tap": formula.identity.tap as Any, "token": formula.identity.token,
            ])
        }
        return try await collect(formulae: formulae)
    }

    private func dependencies(from bytes: Data) throws -> [HomebrewFormulaIdentityV1] {
        guard let text = String(data: bytes, encoding: .utf8) else { throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput }
        let identities = try text.split(whereSeparator: { $0.isNewline }).map { line -> HomebrewFormulaIdentityV1 in
            let name: String
            if line.contains("/") {
                name = String(line)
            } else {
                // Homebrew's --full-name omits the tap for core formulae.
                name = "homebrew/core/\(line)"
                let reference = HomebrewPackageReferenceV1(kind: .formula, identity: name)
                guard (try? canonicalizeHomebrewPackageReferencesV1([reference])) != nil else {
                    throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput
                }
            }
            let p = name.split(separator: "/", omittingEmptySubsequences: false)
            guard p.count == 3, !p[0].isEmpty, !p[1].isEmpty, !p[2].isEmpty else { throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput }
            return try decode(HomebrewFormulaIdentityV1.self, object: ["tap": "\(p[0])/\(p[1])", "token": String(p[2])])
        }
        guard Set(identities).count == identities.count else { throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput }
        return identities
    }

    private func package(identity: HomebrewFormulaIdentityV1, declared: [HomebrewFormulaIdentityV1], installed: [HomebrewFormulaIdentityV1]) throws -> HomebrewDependencyPackageV1 {
        try decode(HomebrewDependencyPackageV1.self, object: ["identity": try value(identity), "declaredDependencies": try value(declared), "installedDependencies": try value(installed)])
    }
    private func value<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }
    private func decode<T: Decodable>(_ type: T.Type, object: Any) throws -> T { try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object)) }
    private func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

public actor HomebrewDependencyEdgePublicationBuffer {
    private var formulae: [HomebrewInventoryFormulaV1] = []
    public init() {}
    public func record(_ snapshot: HomebrewInventorySnapshotV2) {
        formulae = snapshot.content.installed.formulae
    }
    public func consume() -> [HomebrewInventoryFormulaV1] { formulae }
}
