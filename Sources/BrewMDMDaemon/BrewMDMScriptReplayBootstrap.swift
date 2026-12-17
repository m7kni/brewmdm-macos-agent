import BrewMDMMacOSProcess
import BrewMDMReportingTransport
import Foundation

/// Logical only. The transport must verify the echo and configured origin on its authenticated reply.
package struct ScriptReplayBootstrapAuthority: Equatable, Sendable {
    package let origin: String
    package let instanceID: String
    package let deviceID: String
    package let generation: UUID
}

package enum ScriptReplayBootstrapDisposition<Fence: Sendable>: Sendable {
    case pending(Fence)
    case eligible(publicationID: String, recoveryFence: Fence?)
    case refused
    case unknown
}

package struct ScriptReplayBootstrapInspection<Fence: Sendable>: Sendable {
    package let authority: ScriptReplayBootstrapAuthority
    package let disposition: ScriptReplayBootstrapDisposition<Fence>

    package init(authority: ScriptReplayBootstrapAuthority, disposition: ScriptReplayBootstrapDisposition<Fence>) {
        self.authority = authority
        self.disposition = disposition
    }
}

/// An exact acknowledged publication, not authority to start a script.
package struct ScriptReplayBootstrapAcknowledgement: Equatable, Sendable {
    package let authority: ScriptReplayBootstrapAuthority
    package let publicationID: String

    package init(authority: ScriptReplayBootstrapAuthority, publicationID: String) {
        self.authority = authority
        self.publicationID = publicationID
    }
}

package protocol ScriptReplayBootstrapReconciling: Sendable {
    associatedtype Fence: Sendable
    // Inspect must obtain a fresh committed fence. Acknowledge consumes it once under the same
    // binding and authenticated session; the port must not remint, retry or cache either request.
    func inspect(
        authority: ScriptReplayBootstrapAuthority, session: DeviceSessionCredential
    ) async throws -> ScriptReplayBootstrapInspection<Fence>
    func acknowledge(
        _ fence: Fence, proposal: ScriptReplayBootstrapAcknowledgement, session: DeviceSessionCredential
    ) async throws -> ScriptReplayBootstrapAcknowledgement
    func refuse(
        _ reason: ScriptReplayBootstrapStorage.Refusal,
        authority: ScriptReplayBootstrapAuthority, session: DeviceSessionCredential
    ) async throws
}

package enum ScriptReplayBootstrapError: Error, Equatable, Sendable {
    case retry
    case refused
    case history(ScriptReplayBootstrapStorage.Refusal)
}
