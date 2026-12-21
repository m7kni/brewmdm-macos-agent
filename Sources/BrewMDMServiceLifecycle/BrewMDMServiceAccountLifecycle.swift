import Foundation

/// Allocates local account identifiers while excluding the unsigned views of
/// OpenDirectory's negative sentinel identities (for example `nobody`).
package enum BrewMDMServiceIdentifierAllocator {
    package static func allocate(
        userIDs: [uid_t],
        groupIDs: [gid_t]
    ) throws -> (userID: uid_t, groupID: gid_t) {
        guard let maximumUserID = largestLocalIdentifier(userIDs),
              let maximumGroupID = largestLocalIdentifier(groupIDs),
              maximumUserID < UInt32(Int32.max),
              maximumGroupID < UInt32(Int32.max)
        else {
            throw BrewMDMServiceAccountLifecycleError.creationFailed
        }
        return (maximumUserID + 1, maximumGroupID + 1)
    }

    private static func largestLocalIdentifier(_ values: [UInt32]) -> UInt32? {
        values.lazy.filter { Int32(bitPattern: $0) >= 0 }.max()
    }
}

package enum BrewMDMServiceAccountState: Equatable, Sendable {
    case absent
    case exact
    case teardownInProgress
    /// Creation died after making the fixed home and before handing it over:
    /// the home is real, empty, private and still root-owned.
    case interruptedCreation
    case conflicting
}

/// Maps the closed removal state to the installation state. Only a state that
/// would otherwise conflict is offered to the interrupted-creation check.
package enum BrewMDMServiceAccountInspection {
    package static func state(
        removalState: BrewMDMServiceAccountRemovalState,
        isInterruptedCreation: () throws -> Bool
    ) rethrows -> BrewMDMServiceAccountState {
        switch removalState {
        case .absent:
            return .absent
        case .exact(_, _, homePresent: true):
            return .exact
        case .exact(_, _, homePresent: false), .exactGroupOnly, .exactUserOnly:
            return .teardownInProgress
        case .conflicting:
            return try isInterruptedCreation() ? .interruptedCreation : .conflicting
        }
    }
}

/// Closed removal states for the fixed BrewMDM identity. Partial states are
/// safe to resume after a late failure.
package enum BrewMDMServiceAccountRemovalState: Equatable, Sendable {
    case absent
    case exact(userID: UInt32, groupID: UInt32, homePresent: Bool)
    case exactGroupOnly(groupID: UInt32)
    case exactUserOnly(userID: UInt32, groupID: UInt32, homePresent: Bool)
    case conflicting
}

/// Runs the fixed service-account creation transaction and its rollback.
///
/// The home-directory operation is kept separate so its creation can be
/// recorded before later ownership or validation work runs.
package enum BrewMDMServiceAccountCreation {
    @discardableResult
    package static func perform<Home>(
        createRecords: (_ registerRollback: (@escaping () -> Void) -> Void) throws -> Void,
        createHomeDirectory: (_ home: inout Home?) throws -> Void,
        rollbackHomeDirectory: (_ home: Home) throws -> Void,
        verify: () throws -> Void
    ) throws -> Home? {
        var recordRollbacks: [() -> Void] = []
        var home: Home?
        do {
            try createRecords { recordRollbacks.append($0) }
            try createHomeDirectory(&home)
            try verify()
            return home
        } catch let operationError {
            // Leave the records in place if the home could not be restored or
            // removed. It may still be owned by those identities.
            if let home { try rollbackHomeDirectory(home) }
            for rollback in recordRollbacks.reversed() {
                rollback()
            }
            throw operationError
        }
    }
}

package enum BrewMDMServiceAccountRemoval {
    struct Readback {
        let inspectAfterUserDeletion: (ContinuousClock.Instant) throws -> BrewMDMServiceAccountRemovalState
        let verifyAbsentBefore: (ContinuousClock.Instant) throws -> Void
    }

    package static func perform(
        inspectState: @escaping () throws -> BrewMDMServiceAccountRemovalState,
        removeHomeDirectory: (_ userID: UInt32, _ groupID: UInt32) throws -> Void,
        removeUserRecord: (_ userID: UInt32, _ groupID: UInt32) throws -> Void,
        removeGroupRecord: (_ groupID: UInt32) throws -> Void,
        verifyAbsent: @escaping () throws -> Void,
        maximumAttempts: Int = BrewMDMServiceRecordDeletionReadback.maximumAttempts,
        pause: () -> Void = BrewMDMServiceRecordDeletionReadback.pause
    ) throws {
        try perform(
            inspectState: inspectState,
            removeHomeDirectory: removeHomeDirectory,
            removeUserRecord: removeUserRecord,
            removeGroupRecord: removeGroupRecord,
            readback: Readback(
                inspectAfterUserDeletion: { _ in try inspectState() },
                verifyAbsentBefore: { _ in try verifyAbsent() }
            ),
            maximumAttempts: maximumAttempts,
            pause: pause
        )
    }

    static func perform(
        inspectState: () throws -> BrewMDMServiceAccountRemovalState,
        removeHomeDirectory: (_ userID: UInt32, _ groupID: UInt32) throws -> Void,
        removeUserRecord: (_ userID: UInt32, _ groupID: UInt32) throws -> Void,
        removeGroupRecord: (_ groupID: UInt32) throws -> Void,
        readback: Readback,
        maximumAttempts: Int = BrewMDMServiceRecordDeletionReadback.maximumAttempts,
        pause: () -> Void = BrewMDMServiceRecordDeletionReadback.pause
    ) throws {
        switch try inspectState() {
        case .absent:
            // A previous teardown may still be propagating. Require the same
            // bounded whole-account proof below without repeating a deletion.
            break
        case let .exact(userID, groupID, homePresent):
            if homePresent {
                try removeHomeDirectory(userID, groupID)
            }
            try removeUserRecord(userID, groupID)
            // Wait for both directory views and the exact surviving group
            // together. Never retry a deletion or act on a conflicting view.
            try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
                maximumAttempts: maximumAttempts, pause: pause,
                isAbsentBefore: { try readback.inspectAfterUserDeletion($0) == .exactGroupOnly(groupID: groupID) }
            )
            try removeGroupRecord(groupID)
        case let .exactGroupOnly(groupID):
            try removeGroupRecord(groupID)
        case let .exactUserOnly(userID, groupID, homePresent):
            if homePresent {
                try removeHomeDirectory(userID, groupID)
            }
            try removeUserRecord(userID, groupID)
        case .conflicting:
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
        // Include the whole-account proof in the last record's window. A
        // single agreeing lookup of that record alone is not the final proof.
        try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
            maximumAttempts: maximumAttempts, pause: pause,
            isAbsentBefore: {
                try readback.verifyAbsentBefore($0)
                return true
            }
        )
    }
}

/// Waits for the fixed service record's deletion to become visible across the
/// independent POSIX and OpenDirectory read-back paths.
package enum BrewMDMServiceRecordDeletionReadback {
    // At most 60 seconds of pauses per deleted record, including verification.
    package static let maximumAttempts = 241
    package static func pause() { Thread.sleep(forTimeInterval: 0.25) }

    package static func waitForAbsence(
        maximumAttempts: Int,
        pause: () -> Void,
        isAbsent: () throws -> Bool
    ) throws {
        try waitForAbsence(maximumAttempts: maximumAttempts, pause: pause, isAbsentBefore: { _ in try isAbsent() })
    }

    static func waitForAbsence(
        maximumAttempts: Int,
        pause: () -> Void,
        isAbsentBefore: (ContinuousClock.Instant) throws -> Bool
    ) throws {
        guard maximumAttempts > 0 else {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }

        // Child lookup time comes out of the existing wait, not on top of it.
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        for attempt in 1...maximumAttempts {
            guard ContinuousClock.now < deadline else { break }
            do {
                // A failed independent lookup is not evidence of absence. Keep
                // retrying so transient POSIX/OpenDirectory propagation or
                // lookup failures can settle within the bounded window.
                if try isAbsentBefore(deadline) {
                    return
                }
            } catch {
                // Fail closed after the bound below; an unavailable lookup
                // must never be converted into a successful read-back.
            }
            if attempt < maximumAttempts, ContinuousClock.now < deadline {
                pause()
            }
        }
        throw BrewMDMServiceAccountLifecycleError.readbackFailed
    }
}

/// A receipt for this attempt only. A recovered account never grants durable
/// authority to remove the whole account and home during uninstall.
package enum BrewMDMServiceAccountCreationReceipt {
    case fresh(rollback: () throws -> Void)
    case recovered(rollback: () throws -> Void)

    package var ownsWholeAccount: Bool {
        if case .fresh = self { return true }
        return false
    }

    package var rollback: () throws -> Void {
        switch self {
        case let .fresh(rollback), let .recovered(rollback): return rollback
        }
    }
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
    func createBrewMDMServiceAccount() throws -> BrewMDMServiceAccountCreationReceipt
    func removeBrewMDMServiceAccountIfExact() throws
}

package struct BrewMDMServiceAccountLifecycle: Sendable {
    private let system: any BrewMDMServiceAccountSystem

    package init(system: any BrewMDMServiceAccountSystem) {
        self.system = system
    }

    package func ensure() throws -> BrewMDMServiceAccountCreationReceipt? {
        let receipt: BrewMDMServiceAccountCreationReceipt?
        switch try inspectForPreflight() {
        case .exact:
            receipt = nil
        case .teardownInProgress, .conflicting:
            throw BrewMDMServiceAccountLifecycleError.conflictingAccount
        case .absent, .interruptedCreation:
            do {
                receipt = try system.createBrewMDMServiceAccount()
            } catch let error as BrewMDMServiceAccountLifecycleError {
                throw error
            } catch {
                throw BrewMDMServiceAccountLifecycleError.creationFailed
            }
        }
        do {
            try confirmExact()
        } catch {
            // Never leave an account this attempt made without a receipt for
            // it. The rollback re-reads every identity and refuses to delete
            // anything it cannot prove is its own, so a failure here leaves
            // the partial records for the next attempt to resume.
            if let receipt { try? receipt.rollback() }
            throw error
        }
        return receipt
    }

    private func inspectForPreflight() throws -> BrewMDMServiceAccountState {
        do {
            return try system.inspectBrewMDMServiceAccount()
        } catch {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }

    private func confirmExact() throws {
        do {
            guard try system.inspectBrewMDMServiceAccount() == .exact else {
                throw BrewMDMServiceAccountLifecycleError.readbackFailed
            }
        } catch let error as BrewMDMServiceAccountLifecycleError {
            throw error
        } catch {
            throw BrewMDMServiceAccountLifecycleError.readbackFailed
        }
    }
}
