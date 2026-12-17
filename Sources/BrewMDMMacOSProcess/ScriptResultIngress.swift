import BrewMDMProtocol

/// The shared result route must accommodate the larger of the two record types.
package enum ScriptResultIngress {
    package static let maximumRecordBytes = max(
        ManagedScriptLimitsV1.adminResultIngressBytes, ManagedScriptLimitsV1.attributeResultIngressBytes
    )
}
