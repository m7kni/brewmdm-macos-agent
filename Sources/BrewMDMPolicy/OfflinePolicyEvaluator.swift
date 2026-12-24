import BrewMDMDeviceReporting
import BrewMDMProtocol

public typealias OfflinePolicyEvaluationOutcome = OperationPolicyEvaluation
public typealias OfflineCandidatePolicyFinding = OperationCandidatePolicyFinding
public typealias OfflineCandidateClosureFinding = OperationCandidateClosureFinding
public typealias OfflineCandidatePolicyEvaluation = OperationCandidatePolicyEvaluation

/// Bind the shared decision to the same verified policy as the Mac launch guard.
public struct OfflinePolicyEvaluator: Sendable {
    private let decision: OperationPolicy

    /// Native Homebrew also needs the explicit deny lists for forwarded updates.
    package let prohibitedFormulae: [String]
    package let prohibitedCasks: [String]

    package init(lastKnownGood: VerifiedPolicyLastKnownGood) throws {
        try self.init(
            identity: PolicyIdentityV1(
                effectiveRevision: lastKnownGood.effectiveRevision,
                authenticatedEnvelopeDigest: lastKnownGood.authenticatedEnvelopeDigest
            ),
            payload: lastKnownGood.payload,
            versionCeilings: lastKnownGood.versionCeilings
        )
    }

    /// Only the trust manager establishes that no policy is assigned.
    package static func openDefault(identity: PolicyIdentityV1) throws -> Self {
        let open = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
        return try Self(
            identity: identity,
            payload: EffectivePolicyPayloadV2(formulae: open, casks: open),
            versionCeilings: nil
        )
    }

    private init(
        identity: PolicyIdentityV1,
        payload: EffectivePolicyPayloadV2,
        versionCeilings: [VersionCeilingV1]?
    ) throws {
        decision = try OperationPolicy(
            identity: identity, authenticatedPayload: payload, versionCeilings: versionCeilings
        )
        func denied(_ prohibited: [String], kind: EffectivePolicyEnvelopeV2PackageReferenceKind) -> [String] {
            let forbidden = (payload.forbiddenPackages ?? []).filter { $0.kind == kind }.map(\.identity)
            return Set(prohibited + forbidden).sorted()
        }
        prohibitedFormulae = denied(payload.formulae.prohibited, kind: .formula)
        prohibitedCasks = denied(payload.casks.prohibited, kind: .cask)
    }

    public var requiresCandidateLicenceEvidence: Bool { decision.requiresCandidateLicenceEvidence }

    public func evaluate(_ input: PolicyEvaluationInputV2) -> OfflinePolicyEvaluationOutcome {
        decision.evaluate(input)
    }

    public func admission(for input: PolicyPackageEvaluationInputV2) -> PolicyPackageAdmissionV2 {
        decision.admission(for: input)
    }

    public func admissions(for inputs: [PolicyPackageEvaluationInputV2]) -> [PolicyPackageAdmissionV2] {
        decision.admissions(for: inputs)
    }

    package func allowsTap(_ identity: String) -> Bool {
        decision.allowsTap(identity)
    }

    public func evaluateCandidate(
        _ evidence: InstallCandidateLicenceEvidenceV1
    ) -> OfflineCandidatePolicyEvaluation {
        decision.evaluateCandidate(evidence)
    }
}
