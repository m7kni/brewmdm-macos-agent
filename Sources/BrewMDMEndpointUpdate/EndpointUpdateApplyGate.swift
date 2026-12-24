import BrewMDMProtocol
import BrewMDMReleaseVersion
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
        guard let comparison = BrewMDMReleaseVersionOrdering.compare(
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
