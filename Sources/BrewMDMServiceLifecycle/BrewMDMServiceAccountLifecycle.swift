package enum BrewMDMServiceAccountState: Equatable, Sendable {
    case absent
    case exact
    case conflicting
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
        case .conflicting:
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
