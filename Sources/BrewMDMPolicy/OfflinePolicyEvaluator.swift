import BrewMDMProtocol

/// A fixed, non-diagnostic outcome for offline presence and admission checks.
public enum OfflinePolicyEvaluationOutcome: Equatable, Sendable {
    case evaluated(PolicyEvaluationResultV2)
    case denied
}

/// Pure offline evaluation of a previously verified last-known-good policy.
public struct OfflinePolicyEvaluator: Sendable {
    private static let identityValidationPayload = EffectivePolicyPayloadV2(
        formulae: EffectivePolicyRulesV2(
            admission: .open,
            allowed: [],
            required: [],
            prohibited: []
        ),
        casks: EffectivePolicyRulesV2(
            admission: .open,
            allowed: [],
            required: [],
            prohibited: []
        )
    )

    private let payload: EffectivePolicyPayloadV2

    package init(lastKnownGood: VerifiedPolicyLastKnownGood) {
        self.payload = lastKnownGood.payload
    }

    public func evaluate(_ input: PolicyEvaluationInputV2) -> OfflinePolicyEvaluationOutcome {
        guard !input.containsLocalPathInstall,
              Self.areCanonicalIdentities(input.formulae, kind: .formula),
              Self.areCanonicalIdentities(input.casks, kind: .cask),
              Self.areCanonicalIdentities(input.requestedFormulae, kind: .formula),
              Self.areCanonicalIdentities(input.requestedCasks, kind: .cask)
        else { return .denied }

        do {
            return .evaluated(try EffectivePolicyProtocolV2.evaluate(payload, input: input))
        } catch {
            return .denied
        }
    }

    public func admission(
        for input: PolicyPackageEvaluationInputV2
    ) -> PolicyPackageAdmissionV2 {
        do {
            return try EffectivePolicyProtocolV2.evaluateEffectivePolicyPackage(
                payload,
                input: input
            )
        } catch {
            return .denied
        }
    }

    public func admissions(
        for inputs: [PolicyPackageEvaluationInputV2]
    ) -> [PolicyPackageAdmissionV2] {
        do {
            return try EffectivePolicyProtocolV2.evaluateResolvedCollection(
                payload,
                inputs: inputs
            )
        } catch {
            return Array(repeating: .denied, count: inputs.count)
        }
    }

    private static func areCanonicalIdentities(
        _ identities: [String],
        kind: PolicyPackageKindV2
    ) -> Bool {
        identities.allSatisfy { identity in
            let input = PolicyPackageEvaluationInputV2(
                kind: kind,
                identity: identity,
                isLocalPath: false
            )
            return (try? EffectivePolicyProtocolV2.evaluateEffectivePolicyPackage(
                identityValidationPayload,
                input: input
            )) == .admitted
        }
    }
}
