import BrewMDMProtocol
import Foundation

package enum EndpointUpdateForwardApplyDecision: Equatable, Sendable {
    case apply
    case alreadyInstalled
}

package enum EndpointUpdateForwardApplyGateError: Error, Equatable, Sendable {
    case invalidVersion
    case notForward
    case rollbackFloor
    case persistence
}

/// Root-side authority for the two facts that a signed manifest cannot prove:
/// the installed release is moving strictly forward and its monotonic floor has
/// not been lowered. The network-facing daemon never constructs this gate.
package struct EndpointUpdateForwardApplyGate<Floor: EndpointUpdateRollbackFloorStore>: Sendable {
    private let floorStore: Floor

    package init(floorStore: Floor) {
        self.floorStore = floorStore
    }

    package func decide(
        manifest: EndpointUpdateManifestV1,
        installedReleaseVersion: String
    ) throws -> EndpointUpdateForwardApplyDecision {
        guard let comparison = EndpointUpdateVersionOrdering.compare(
            manifest.releaseVersion,
            installedReleaseVersion
        ) else {
            throw EndpointUpdateForwardApplyGateError.invalidVersion
        }
        if comparison == .orderedSame { return .alreadyInstalled }
        guard comparison == .orderedDescending else {
            throw EndpointUpdateForwardApplyGateError.notForward
        }
        do {
            switch try floorStore.advance(to: manifest.rollbackFloor) {
            case .advanced, .unchanged:
                return .apply
            case .rejected:
                throw EndpointUpdateForwardApplyGateError.rollbackFloor
            }
        } catch let error as EndpointUpdateForwardApplyGateError {
            throw error
        } catch {
            throw EndpointUpdateForwardApplyGateError.persistence
        }
    }
}

package enum EndpointUpdateVersionOrdering {
    package static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let lhs = parse(lhs), let rhs = parse(rhs) else { return nil }
        return compare(lhs, rhs)
    }

    private struct ParsedVersion {
        let core: [UInt64]
        let prerelease: [Identifier]?
    }

    private enum Identifier {
        case numeric(UInt64)
        case text(String)
    }

    private static func parse(_ value: String) -> ParsedVersion? {
        let buildParts = value.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard !buildParts[0].isEmpty,
              buildParts.count == 1 || !buildParts[1].isEmpty
        else { return nil }
        let releaseParts = buildParts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let components = releaseParts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !components.isEmpty else { return nil }
        var core: [UInt64] = []
        for component in components {
            guard !component.isEmpty,
                  component.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = UInt64(component)
            else { return nil }
            core.append(number)
        }
        let prerelease: [Identifier]?
        if releaseParts.count == 1 {
            prerelease = nil
        } else {
            let parts = releaseParts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !parts.isEmpty,
                  parts.allSatisfy({ part in
                      !part.isEmpty && part.allSatisfy({
                          $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
                      })
                  })
            else { return nil }
            prerelease = parts.map { part in
                if part.allSatisfy({ $0.isNumber }), let number = UInt64(part) {
                    return .numeric(number)
                }
                return .text(String(part))
            }
        }
        return ParsedVersion(core: core, prerelease: prerelease)
    }

    private static func compare(_ lhs: ParsedVersion, _ rhs: ParsedVersion) -> ComparisonResult {
        let sharedCore = min(lhs.core.count, rhs.core.count)
        for index in 0..<sharedCore {
            if lhs.core[index] < rhs.core[index] { return .orderedAscending }
            if lhs.core[index] > rhs.core[index] { return .orderedDescending }
        }
        if lhs.core.count != rhs.core.count {
            let remainder = lhs.core.count > rhs.core.count
                ? lhs.core.dropFirst(sharedCore) : rhs.core.dropFirst(sharedCore)
            if !remainder.allSatisfy({ $0 == 0 }) {
                return lhs.core.count > rhs.core.count ? .orderedDescending : .orderedAscending
            }
        }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return .orderedSame
        case (nil, .some): return .orderedDescending
        case (.some, nil): return .orderedAscending
        case let (.some(lhsParts), .some(rhsParts)):
            let shared = min(lhsParts.count, rhsParts.count)
            for index in 0..<shared {
                let result = compare(lhsParts[index], rhsParts[index])
                if result != .orderedSame { return result }
            }
            if lhsParts.count == rhsParts.count { return .orderedSame }
            return lhsParts.count < rhsParts.count ? .orderedAscending : .orderedDescending
        }
    }

    private static func compare(_ lhs: Identifier, _ rhs: Identifier) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (.numeric(a), .numeric(b)):
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        case (.numeric, .text): return .orderedAscending
        case (.text, .numeric): return .orderedDescending
        case let (.text(a), .text(b)):
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        }
    }
}
