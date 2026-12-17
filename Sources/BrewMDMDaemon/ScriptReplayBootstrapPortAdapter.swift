import BrewMDMDeviceIdentity
import BrewMDMMacOSProcess
import BrewMDMReportingTransport

/// Binds the passive bootstrap port to the authenticated readiness exchange. The custodian
/// owns the live binding check; the transport verifies the origin and echoed coordinates.
package struct ScriptReplayBootstrapPortAdapter: ScriptReplayBootstrapReconciling {
    package typealias Fence = ScriptReadinessInspection

    private let transport: ScriptReadinessTransport

    package init(transport: URLSessionAgentHTTPTransport) {
        self.transport = ScriptReadinessTransport(
            transport: transport, resultIngressBytes: ScriptResultIngress.maximumRecordBytes
        )
    }

    package func inspect(
        authority: ScriptReplayBootstrapAuthority, session: DeviceSessionCredential
    ) async throws -> ScriptReplayBootstrapInspection<Fence> {
        let inspection = try await transport.inspectScriptReadiness(
            binding: Self.binding(for: authority), credential: session
        )
        let disposition: ScriptReplayBootstrapDisposition<Fence>
        switch inspection.disposition.state {
        case .pending:
            disposition = .pending(inspection)
        case .eligible:
            guard let publicationID = inspection.disposition.publicationID else {
                throw AgentHTTPTransportError.invalidResponse
            }
            // An unheld publication was already acknowledged. A storage hold instead needs
            // a fresh acknowledgement after the custodian validates that same publication.
            let recoveryFence = inspection.disposition.reason == .storageUnavailable ? inspection : nil
            disposition = .eligible(publicationID: publicationID, recoveryFence: recoveryFence)
        case .refused:
            disposition = .refused
        case .unknown:
            disposition = .unknown
        }
        return ScriptReplayBootstrapInspection(authority: authority, disposition: disposition)
    }

    package func acknowledge(
        _ fence: Fence, proposal: ScriptReplayBootstrapAcknowledgement, session: DeviceSessionCredential
    ) async throws -> ScriptReplayBootstrapAcknowledgement {
        // The opaque transport fence matches the binding, exact credential and any inspected
        // publication, and is consumed before dispatch even if the reply never arrives.
        let reply = try await transport.acknowledgeScriptReadiness(
            binding: Self.binding(for: proposal.authority), inspection: fence,
            publicationID: proposal.publicationID, credential: session
        )
        guard reply.state != .refused else { throw ScriptReplayBootstrapError.refused }
        guard reply.state == .eligible, reply.reason == nil,
              let publicationID = reply.publicationID, publicationID == proposal.publicationID else {
            throw AgentHTTPTransportError.invalidResponse
        }
        return ScriptReplayBootstrapAcknowledgement(authority: proposal.authority, publicationID: publicationID)
    }

    package func refuse(
        _ reason: ScriptReplayBootstrapStorage.Refusal,
        authority: ScriptReplayBootstrapAuthority, session: DeviceSessionCredential
    ) async throws {
        let wireReason: ScriptReadinessRefusal = switch reason {
        case .historyMissing: .historyMissing
        case .historyInvalid: .historyInvalid
        case .storageUnavailable: .storageUnavailable
        }
        _ = try await transport.refuseScriptReadiness(
            binding: Self.binding(for: authority), reason: wireReason, credential: session
        )
    }

    private static func binding(for authority: ScriptReplayBootstrapAuthority) throws -> ScriptReadinessBinding {
        try ScriptReadinessBinding(
            origin: authority.origin, instanceID: authority.instanceID, deviceID: authority.deviceID,
            generation: authority.generation.uuidString.lowercased()
        )
    }
}
