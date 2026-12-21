import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMReportingTransport
import Foundation

/// The policy the containment process enforces for a signed-in user's brew
/// command (macos-agent #665).
///
/// A verified last-known-good policy is used as it is. When none can be read,
/// the process asks the control plane once. Only a current "no policy assigned"
/// answer opens the device, and only through the verified trust the policy store
/// already holds. Every other failure keeps the refusal it had: an unreachable
/// control plane, a damaged store and a policy that fails verification are not
/// "no policy".
package actor BrewMDMContainmentPolicyContextSource: HomebrewPolicyEnforcementContextProviding {
    private let cached: @Sendable () async throws -> PolicyEnforcementContext
    private let refresh: @Sendable () async throws -> Void
    private let openDefault: @Sendable () async throws -> PolicyEnforcementContext
    private var noPolicyAssignedConfirmed = false

    package init(
        cached: @escaping @Sendable () async throws -> PolicyEnforcementContext,
        refresh: @escaping @Sendable () async throws -> Void,
        openDefault: @escaping @Sendable () async throws -> PolicyEnforcementContext
    ) {
        self.cached = cached
        self.refresh = refresh
        self.openDefault = openDefault
    }

    package func enforcementContext() async throws -> PolicyEnforcementContext {
        let failure: any Error
        do {
            return try await cached()
        } catch {
            failure = error
        }
        if !noPolicyAssignedConfirmed {
            do {
                try await refresh()
                return try await cached()
            } catch PolicyRefreshError.noPolicyAssigned {
                noPolicyAssignedConfirmed = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw failure
            }
        }
        // The open default is minted again at each call. It exists only while
        // the store holds trust and no policy, so a policy accepted meanwhile
        // ends it here and at the launch guard.
        return try await openDefault()
    }

    /// For the scheduled run, which refreshes before every read: a device that
    /// holds trust only and has no policy assigned is not a refresh failure, and
    /// the read that follows decides. A device that still holds an accepted
    /// policy keeps the refusal it had, so the scheduled run never reconciles a
    /// cached policy the server has stopped assigning. `holdsPolicy` defaults to
    /// true: unless the caller can say the device holds none, the refusal stands.
    package static func refreshTolerating(
        noPolicyAssigned refresh: @escaping @Sendable () async throws -> Void,
        holdsPolicy: @escaping @Sendable () async -> Bool = { true }
    ) -> @Sendable () async throws -> Void {
        return {
            do {
                try await refresh()
            } catch PolicyRefreshError.noPolicyAssigned {
                if await holdsPolicy() { throw PolicyRefreshError.noPolicyAssigned }
            }
        }
    }
}
