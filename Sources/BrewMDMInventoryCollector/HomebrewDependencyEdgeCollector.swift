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
        let names = formulae.map { formula in formula.tap.map { "\($0)/\(formula.token)" } ?? formula.token }
        let declared: [String: [HomebrewFormulaIdentityV1]]
        let installed: [String: [HomebrewFormulaIdentityV1]]
        do {
            declared = try await edges(of: names, observation: .declared)
            installed = try await edges(of: names, observation: .installed)
        } catch let error as HomebrewDependencyEdgeCollectorError { throw error
        } catch { throw HomebrewDependencyEdgeCollectorError.commandFailed }
        for (formula, name) in zip(formulae, names) {
            packages.append(try package(identity: formula, declared: declared[name] ?? [], installed: installed[name] ?? []))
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

    /// Every name asked for has an entry in the result.
    private func edges(
        of names: [String], observation: HomebrewDependencyObservation
    ) async throws -> [String: [HomebrewFormulaIdentityV1]] {
        var edges: [String: [HomebrewFormulaIdentityV1]] = [:]
        for batch in HomebrewDependencyOutput.batches(of: names) {
            let listed = try HomebrewDependencyOutput.grouped(
                try await runner.dependencies(forEach: batch, observation: observation)
            )
            for name in batch {
                let direct: [String]
                if let found = listed[name] {
                    direct = found
                } else {
                    // A renamed formula is listed under its new name, so ask
                    // for it alone, where the output needs no name to match.
                    direct = try HomebrewDependencyOutput.single(
                        try await runner.dependencies(for: name, observation: observation)
                    )
                }
                guard UInt64(direct.count) <= HomebrewDependencyEdgesLimitsV1.maximumEdgesPerPackage else {
                    throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput
                }
                edges[name] = try direct.map(identity)
            }
        }
        return edges
    }

    /// Splits a name that carries its tap.
    private func identity(_ name: String) throws -> HomebrewFormulaIdentityV1 {
        let parts = name.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { throw HomebrewDependencyEdgeCollectorError.invalidDependencyOutput }
        return try decode(HomebrewFormulaIdentityV1.self, object: ["tap": "\(parts[0])/\(parts[1])", "token": parts[2]])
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
