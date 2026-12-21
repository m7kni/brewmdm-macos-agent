import BrewMDMProtocol

/// The shared result route must accommodate the larger of the two record types.
package enum ScriptResultIngress {
    package static let maximumRecordBytes = max(
        ManagedScriptLimitsV1.adminResultIngressBytes, ManagedScriptLimitsV1.attributeResultIngressBytes
    )
}

/// The server refused a pending result record itself, not the session or its
/// own availability. The same bytes can never be accepted, so the ledger drops
/// them instead of resending them.
package struct ScriptResultRejected: Error, Equatable, Sendable {
    package init() {}
}
