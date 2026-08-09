package enum BrewMDMServiceAccountState: Equatable, Sendable {
    case absent
    case exact
    case teardownInProgress
    case conflicting
}

/// Closed removal states for the fixed BrewMDM identity. The two partial
/// states are reachable only in the removal order below and are therefore
/// safe to resume after a late failure.
package enum BrewMDMServiceAccountRemovalState: Equatable, Sendable {
    case absent
    case exact(userID: UInt32, groupID: UInt32, homePresent: Bool)
    case exactGroupOnly(groupID: UInt32)
    case conflicting
}

package enum BrewMDMServiceAccountRemoval {
    package static func perform(
        inspectState: () throws -> BrewMDMServiceAccountRemovalState,
        removeHomeDirectory: (_ userID: UInt32, _ groupID: UInt32) throws -> Void,
        removeUserRecord: (_ userID: UInt32, _ groupID: UInt32) throws -> Void,
        removeGroupRecord: (_ groupID: UInt32) throws -> Void,
        verifyAbsent: () throws -> Void
    ) throws {
        switch try inspectState() {
        case .absent:
            try verifyAbsent()
        case let .exact(userID, groupID, homePresent):
            if homePresent {
                try removeHomeDirectory(userID, groupID)
            }
            try removeUserRecord(userID, groupID)
            try removeGroupRecord(groupID)
            try verifyAbsent()
        case let .exactGroupOnly(groupID):
            try removeGroupRecord(groupID)
            try verifyAbsent()
        case .conflicting:
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }
}

package enum BrewMDMServiceAccountLifecycleOutcome: Equatable, Sendable {
    case created
    case alreadyPresent
}

package enum BrewMDMServiceAccountLifecycleError: Error, Equatable, Sendable {
    case conflictingAccount
    case creationFailed
    case readbackFailed
}

/// Closed installation boundary for the fixed `brewmdm` service identity.
///
/// Implementations may only inspect or create that one identity. They cannot be
/// used as a generic account-management or command-execution surface.
package protocol BrewMDMServiceAccountSystem: Sendable {
    func inspectBrewMDMServiceAccount() throws -> BrewMDMServiceAccountState
    func createBrewMDMServiceAccount() throws
    func removeBrewMDMServiceAccountIfExact() throws
}

package struct BrewMDMServiceAccountLifecycle: Sendable {
    private let system: any BrewMDMServiceAccountSystem

    package init(system: any BrewMDMServiceAccountSystem) {
        self.system = system
    }

    package func ensure() throws -> BrewMDMServiceAccountLifecycleOutcome {
        switch try inspectForPreflight() {
        case .exact:
            return try confirm(.alreadyPresent)
        case .teardownInProgress, .conflicting:
            throw BrewMDMServiceAccountLifecycleError.conflictingAccount
        case .absent:
            do {
                try system.createBrewMDMServiceAccount()
            } catch let error as BrewMDMServiceAccountLifecycleError {
                throw error
            } catch {
                throw BrewMDMServiceAccountLifecycleError.creationFailed
            }
            return try confirm(.created)
        }
    }

    private func inspectForPreflight() throws -> BrewMDMServiceAccountState {
        do {
            return try system.inspectBrewMDMServiceAccount()
        } catch {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }

    private func confirm(
        _ outcome: BrewMDMServiceAccountLifecycleOutcome
    ) throws -> BrewMDMServiceAccountLifecycleOutcome {
        do {
            guard try system.inspectBrewMDMServiceAccount() == .exact else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
            return outcome
        } catch let error as BrewMDMServiceAccountLifecycleError {
            throw error
        } catch {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }
}
