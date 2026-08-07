import BrewMDMInventoryCore
import BrewMDMProtocol
import Foundation

public enum HomebrewCommand: Sendable {
    case inventory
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

public protocol HomebrewInventoryClock: Sendable {
    func now() async -> Date
}

public enum HomebrewInventoryCollectorError: Error, Equatable, Sendable {
    case inventoryCommandFailed
    case outdatedCommandFailed
    case versionCommandFailed
    case invalidInventorySource
    case invalidVersionOutput
    case invalidSnapshot
}

extension HomebrewInventoryCollectorError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .inventoryCommandFailed:
            "Homebrew inventory command failed"
        case .outdatedCommandFailed:
            "Homebrew outdated command failed"
        case .versionCommandFailed:
            "Homebrew version command failed"
        case .invalidInventorySource:
            "Homebrew inventory source is invalid"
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

    public func collect(agentVersion: String) async throws -> HomebrewInventorySnapshotV2 {
        let inventoryOutput: HomebrewCommandOutput
        do {
            inventoryOutput = try await runner.run(.inventory)
        } catch {
            throw HomebrewInventoryCollectorError.inventoryCommandFailed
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
            catalogueMetadata = try HomebrewInventorySourceV2.decodeCatalogueMetadata(
                inventoryOutput.stdout
            )
        } catch {
            throw HomebrewInventoryCollectorError.invalidInventorySource
        }

        let outdated: HomebrewInventoryOutdatedProjectionV2
        do {
            outdated = try HomebrewInventorySourceV2.decodeOutdatedAndProject(
                outdatedOutput.stdout,
                installed: installed
            )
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
