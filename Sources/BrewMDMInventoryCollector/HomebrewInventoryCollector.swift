import BrewMDMBuild
import BrewMDMInventoryCore
import BrewMDMProtocol
import Foundation

public enum HomebrewCommand: Sendable {
    case inventory
    case formulaMetadata([String])
    case outdated
    case version
}

public struct HomebrewCommandOutput: Equatable, Sendable {
    public let stdout: Data

    public init(stdout: Data) {
        self.stdout = stdout
    }
}

public protocol HomebrewCommandRunning: Sendable {
    func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput
}

public enum HomebrewDependencyObservation: Equatable, Sendable { case declared, installed }
public protocol HomebrewDependencyCommandRunning: Sendable {
    func dependencies(for formula: String, observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput
    /// The same query for several formulae in one command. The output names each
    /// formula, and any formula that fails makes the whole command fail.
    func dependencies(forEach formulae: [String], observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput
}

public protocol HomebrewInventoryClock: Sendable {
    func now() async -> Date
}

public enum HomebrewInventoryCollectorError: Error, Equatable, Sendable {
    case inventoryCommandFailed
    case formulaMetadataCommandFailed
    case outdatedCommandFailed
    case versionCommandFailed
    case invalidCatalogueFormulaIdentities
    case invalidInventorySource
    case invalidInventoryProjection(HomebrewInventoryProtocolError)
    case invalidVersionOutput
    case invalidSnapshot
}

extension HomebrewInventoryCollectorError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .inventoryCommandFailed:
            "Homebrew inventory command failed"
        case .formulaMetadataCommandFailed:
            "Homebrew formula metadata command failed"
        case .outdatedCommandFailed:
            "Homebrew outdated command failed"
        case .versionCommandFailed:
            "Homebrew version command failed"
        case .invalidCatalogueFormulaIdentities:
            "Homebrew catalogue formula identities are invalid"
        case .invalidInventorySource:
            "Homebrew inventory source is invalid"
        case .invalidInventoryProjection(let error):
            error.description
        case .invalidVersionOutput:
            "Homebrew version output is invalid"
        case .invalidSnapshot:
            "Homebrew inventory snapshot is invalid"
        }
    }
}

public struct HomebrewInventoryCollector: Sendable {
    private let runner: any HomebrewCommandRunning
    private let clock: any HomebrewInventoryClock

    public init(
        runner: any HomebrewCommandRunning,
        clock: any HomebrewInventoryClock
    ) {
        self.runner = runner
        self.clock = clock
    }

    public static func decodeGreedyOutdated(
        _ output: HomebrewCommandOutput,
        installed: HomebrewInventoryContentV1
    ) throws -> HomebrewInventoryOutdatedProjectionV2 {
        try GreedyOutdatedProjectionDecoder.decode(
            output.stdout,
            installed: installed
        )
    }

    public func collect(
        agentVersion: String,
        catalogueFormulaIdentities: [String]
    ) async throws -> HomebrewInventorySnapshotV2 {
        let formulaReferences = catalogueFormulaIdentities.map {
            HomebrewPackageReferenceV1(kind: .formula, identity: $0)
        }
        guard (try? canonicalizeHomebrewPackageReferencesV1(formulaReferences))
            == formulaReferences
        else {
            throw HomebrewInventoryCollectorError.invalidCatalogueFormulaIdentities
        }

        let inventoryOutput: HomebrewCommandOutput
        do {
            inventoryOutput = try await runner.run(.inventory)
        } catch {
            throw HomebrewInventoryCollectorError.inventoryCommandFailed
        }

        let formulaMetadataOutput: HomebrewCommandOutput?
        if catalogueFormulaIdentities.isEmpty {
            formulaMetadataOutput = nil
        } else {
            do {
                formulaMetadataOutput = try await runner.run(
                    .formulaMetadata(catalogueFormulaIdentities)
                )
            } catch {
                throw HomebrewInventoryCollectorError.formulaMetadataCommandFailed
            }
        }

        let outdatedOutput: HomebrewCommandOutput
        do {
            outdatedOutput = try await runner.run(.outdated)
        } catch {
            throw HomebrewInventoryCollectorError.outdatedCommandFailed
        }

        let versionOutput: HomebrewCommandOutput
        do {
            versionOutput = try await runner.run(.version)
        } catch {
            throw HomebrewInventoryCollectorError.versionCommandFailed
        }

        let installed: HomebrewInventoryContentV1
        let catalogueMetadata: [HomebrewInventoryCatalogueMetadataEntryV2]
        do {
            installed = try HomebrewInventorySourceV2.decodeAndProject(inventoryOutput.stdout)
            if let formulaMetadataOutput {
                catalogueMetadata = try HomebrewInventorySourceV2.decodeCatalogueMetadata(
                    formulaMetadataOutput.stdout
                )
                guard catalogueMetadata.allSatisfy({ $0.kind == .formula }),
                      catalogueMetadata.map(\.identity) == catalogueFormulaIdentities
                else {
                    throw HomebrewInventoryCollectorError.invalidInventorySource
                }
            } else {
                catalogueMetadata = []
            }
        } catch let error as HomebrewInventorySourceError {
            if case .invalidProjectedContent(let protocolError) = error {
                throw HomebrewInventoryCollectorError.invalidInventoryProjection(protocolError)
            }
            throw HomebrewInventoryCollectorError.invalidInventorySource
        } catch {
            throw HomebrewInventoryCollectorError.invalidInventorySource
        }

        let outdated: HomebrewInventoryOutdatedProjectionV2
        do {
            outdated = try HomebrewInventorySourceV2.decodeOutdatedAndProject(
                outdatedOutput.stdout,
                installed: installed
            )
        } catch let error as HomebrewInventorySourceError {
            if case .invalidProjectedContent(let protocolError) = error {
                throw HomebrewInventoryCollectorError.invalidInventoryProjection(protocolError)
            }
            throw HomebrewInventoryCollectorError.invalidInventorySource
        } catch {
            throw HomebrewInventoryCollectorError.invalidInventorySource
        }

        let sourceVersions: HomebrewInventorySourceVersionsV1
        do {
            sourceVersions = try HomebrewInventorySourceV2.parseVersions(versionOutput.stdout)
        } catch {
            throw HomebrewInventoryCollectorError.invalidVersionOutput
        }

        let collectedAt = Self.timestamp(await clock.now())
        do {
            let content = HomebrewInventoryContentV2(
                hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
                installed: installed,
                outdated: outdated,
                catalogueMetadata: catalogueMetadata
            )
            let snapshot = HomebrewInventorySnapshotV2(
                collectedAt: collectedAt,
                agentVersion: agentVersion,
                endpointUpdateVariant: BrewMDMAgentBuild.variant.endpointUpdateVariant,
                sourceVersions: sourceVersions,
                content: content,
                contentHash: try HomebrewInventoryConformance.contentHash(for: content)
            )
            try HomebrewInventoryConformance.verify(snapshot)
            return snapshot
        } catch {
            throw HomebrewInventoryCollectorError.invalidSnapshot
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter.string(from: date)
    }
}

private enum GreedyOutdatedProjectionDecoder {
    static func decode(
        _ data: Data,
        installed: HomebrewInventoryContentV1
    ) throws -> HomebrewInventoryOutdatedProjectionV2 {
        guard data.count <= HomebrewInventoryLimits.maximumContentEncodedBytes else {
            throw HomebrewInventorySourceError.limitExceeded
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formulae = root["formulae"] as? [[String: Any]],
              let casks = root["casks"] as? [[String: Any]],
              formulae.count <= HomebrewInventoryLimits.maximumPackageRecords,
              casks.count <= HomebrewInventoryLimits.maximumPackageRecords - formulae.count
        else { throw HomebrewInventorySourceError.invalidSource }

        let formulaNames = try names(from: formulae)
        let caskNames = try names(from: casks)
        var transientInstalled = installed
        for index in transientInstalled.formulae.indices {
            transientInstalled.formulae[index].outdated = matches(
                transientInstalled.formulae[index].identity,
                names: formulaNames
            )
        }
        for index in transientInstalled.casks.indices {
            transientInstalled.casks[index].outdated = matches(
                transientInstalled.casks[index].identity,
                names: caskNames
            )
        }
        return try HomebrewInventorySourceV2.decodeOutdatedAndProject(
            data,
            installed: transientInstalled
        )
    }

    private static func names(from records: [[String: Any]]) throws -> Set<String> {
        var names = Set<String>()
        for record in records {
            guard let name = record["name"] as? String,
                  !name.isEmpty,
                  names.insert(name).inserted
            else { throw HomebrewInventorySourceError.invalidSource }
        }
        return names
    }

    private static func matches(
        _ identity: HomebrewInventoryIdentityV1,
        names: Set<String>
    ) -> Bool {
        names.contains(identity.token)
            || identity.tap.map { names.contains("\($0)/\(identity.token)") } == true
    }
}
