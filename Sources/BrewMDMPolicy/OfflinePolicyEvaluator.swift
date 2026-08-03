import BrewMDMProtocol

/// A fixed, non-diagnostic outcome for offline presence and admission checks.
public enum OfflinePolicyEvaluationOutcome: Equatable, Sendable {
    case evaluated(PolicyEvaluationResultV1)
    case denied
}

/// Pure offline evaluation of a previously verified last-known-good policy.
public struct OfflinePolicyEvaluator: Sendable {
    private static let identityValidationPayload = EffectivePolicyPayloadV1(
        formulae: EffectivePolicyRulesV1(
            admission: .open,
            allowed: [],
            required: [],
            prohibited: []
        ),
        casks: EffectivePolicyRulesV1(
            admission: .open,
            allowed: [],
            required: [],
            prohibited: []
        )
    )

    private let payload: EffectivePolicyPayloadV1

    package init(lastKnownGood: VerifiedPolicyLastKnownGood) {
        self.payload = lastKnownGood.payload
    }

    public func evaluate(_ input: PolicyEvaluationInputV1) -> OfflinePolicyEvaluationOutcome {
        guard !input.containsLocalPathInstall,
              Self.areCanonicalIdentities(input.formulae, kind: .formula),
              Self.areCanonicalIdentities(input.casks, kind: .cask),
              Self.areCanonicalIdentities(input.requestedFormulae, kind: .formula),
              Self.areCanonicalIdentities(input.requestedCasks, kind: .cask)
        else { return .denied }

        do {
            return .evaluated(try EffectivePolicyProtocolV1.evaluate(payload, input: input))
        } catch {
            return .denied
        }
    }

    public func admission(
        for input: PolicyPackageEvaluationInputV1
    ) -> PolicyPackageAdmissionV1 {
        do {
            return try EffectivePolicyProtocolV1.evaluateEffectivePolicyPackage(
                payload,
                input: input
            )
        } catch {
            return .denied
        }
    }

    public func admissions(
        for inputs: [PolicyPackageEvaluationInputV1]
    ) -> [PolicyPackageAdmissionV1] {
        do {
            return try EffectivePolicyProtocolV1.evaluateResolvedCollection(
                payload,
                inputs: inputs
            )
        } catch {
            return Array(repeating: .denied, count: inputs.count)
        }
    }

    private static func areCanonicalIdentities(
        _ identities: [String],
        kind: PolicyPackageKindV1
    ) -> Bool {
        identities.allSatisfy { identity in
            let input = PolicyPackageEvaluationInputV1(
                kind: kind,
                identity: identity,
                isLocalPath: false
            )
            return (try? EffectivePolicyProtocolV1.evaluateEffectivePolicyPackage(
                identityValidationPayload,
                input: input
            )) == .admitted
        }
    }
}
