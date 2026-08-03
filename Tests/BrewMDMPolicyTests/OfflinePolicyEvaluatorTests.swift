import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMPolicy

@Suite("Offline policy evaluator")
struct OfflinePolicyEvaluatorTests {
    @Test("open admission accepts a resolved canonical identity")
    func openAdmission() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )

        #expect(
            evaluator.admission(
                for: PolicyPackageEvaluationInputV1(
                    kind: .formula,
                    identity: "homebrew/core/git",
                    isLocalPath: false
                )
            ) == .admitted
        )
    }

    @Test("formula and cask admission remain separate")
    func formulaAndCaskSeparation() throws {
        let identity = "homebrew/core/git"
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .allowlist, allowed: [identity]),
            casks: rules(admission: .allowlist)
        )

        #expect(
            evaluator.admission(
                for: PolicyPackageEvaluationInputV1(
                    kind: .formula,
                    identity: identity,
                    isLocalPath: false
                )
            ) == .admitted
        )
        #expect(
            evaluator.admission(
                for: PolicyPackageEvaluationInputV1(
                    kind: .cask,
                    identity: identity,
                    isLocalPath: false
                )
            ) == .denied
        )
    }

    @Test("an empty allowlist is deny-all")
    func emptyAllowlistDeniesAll() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .allowlist),
            casks: rules(admission: .allowlist)
        )

        #expect(
            evaluator.admission(
                for: PolicyPackageEvaluationInputV1(
                    kind: .formula,
                    identity: "homebrew/core/git",
                    isLocalPath: false
                )
            ) == .denied
        )
    }

    @Test("required presence, prohibited presence, and denied requests retain protocol precedence")
    func requiredProhibitedAndDeniedFacts() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(
                admission: .open,
                required: ["homebrew/core/curl", "homebrew/core/git"],
                prohibited: ["homebrew/core/wget"]
            ),
            casks: rules(admission: .open)
        )
        let input = PolicyEvaluationInputV1(
            formulae: ["homebrew/core/git", "homebrew/core/wget"],
            casks: [],
            requestedFormulae: ["homebrew/core/wget"],
            requestedCasks: [],
            containsLocalPathInstall: false
        )

        #expect(
            evaluator.evaluate(input) == .evaluated(
                PolicyEvaluationResultV1(
                    prohibitedFormulae: ["homebrew/core/wget"],
                    prohibitedCasks: [],
                    missingRequiredFormulae: ["homebrew/core/curl"],
                    missingRequiredCasks: [],
                    deniedFormulae: ["homebrew/core/wget"],
                    deniedCasks: [],
                    localPathInstallDenied: false
                )
            )
        )
    }

    @Test("already-resolved dependencies are evaluated as separate collection members")
    func resolvedDependencyCollection() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(
                admission: .allowlist,
                allowed: ["homebrew/core/app"],
                prohibited: ["homebrew/core/wget"]
            ),
            casks: rules(admission: .open)
        )

        #expect(
            evaluator.admissions(
                for: [
                    PolicyPackageEvaluationInputV1(
                        kind: .formula,
                        identity: "homebrew/core/app",
                        isLocalPath: false
                    ),
                    PolicyPackageEvaluationInputV1(
                        kind: .formula,
                        identity: "homebrew/core/wget",
                        isLocalPath: false
                    ),
                ]
            ) == [.admitted, .denied]
        )
    }

    @Test("local paths and malformed identities fail closed")
    func malformedInputsFailClosed() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open)
        )

        for input in [
            PolicyPackageEvaluationInputV1(
                kind: .formula,
                identity: "homebrew/core/git",
                isLocalPath: true
            ),
            PolicyPackageEvaluationInputV1(
                kind: .formula,
                identity: nil,
                isLocalPath: false
            ),
            PolicyPackageEvaluationInputV1(
                kind: .formula,
                identity: "../local.rb",
                isLocalPath: false
            ),
        ] {
            #expect(evaluator.admission(for: input) == .denied)
        }

        #expect(
            evaluator.evaluate(
                PolicyEvaluationInputV1(
                    formulae: [],
                    casks: [],
                    requestedFormulae: ["/private/secret/local.rb"],
                    requestedCasks: [],
                    containsLocalPathInstall: true
                )
            ) == .denied
        )
        #expect(
            evaluator.evaluate(
                PolicyEvaluationInputV1(
                    formulae: ["not-a-canonical-identity"],
                    casks: [],
                    requestedFormulae: [],
                    requestedCasks: [],
                    containsLocalPathInstall: false
                )
            ) == .denied
        )
    }

    private func makeEvaluator(
        formulae: EffectivePolicyRulesV1,
        casks: EffectivePolicyRulesV1
    ) throws -> OfflinePolicyEvaluator {
        let payload = EffectivePolicyPayloadV1(formulae: formulae, casks: casks)
        let payloadBytes = try EffectivePolicyProtocolV1.canonicalPayloadBytes(payload)
        let privateKey = P256.Signing.PrivateKey()
        let publicKey = EffectivePolicyProtocolV1.encodeCanonicalBase64URL(
            privateKey.publicKey.x963Representation
        )
        let fingerprint = try EffectivePolicyProtocolV1.keyFingerprint(publicKey)
        let pinnedTrust = PolicyPinnedTrustV1(
            organizationId: "10000000-0000-4000-8000-000000000001",
            deviceId: "20000000-0000-4000-8000-000000000002",
            policyKeyEpoch: 7,
            policyRootPublicKey: publicKey,
            policyRootFingerprint: fingerprint
        )
        var envelope = EffectivePolicyEnvelopeV1(
            organizationId: pinnedTrust.organizationId,
            deviceId: pinnedTrust.deviceId,
            baselineRevision: 11,
            effectiveRevision: 13,
            signingKeyEpoch: pinnedTrust.policyKeyEpoch,
            issuedAt: 1_800_000_000,
            payload: payload,
            canonicalPayloadSha256: EffectivePolicyProtocolV1.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: payloadBytes))
            ),
            canonicalPayloadLength: UInt64(payloadBytes.count),
            signatures: [
                EffectivePolicySignatureV1(
                    epoch: pinnedTrust.policyKeyEpoch,
                    signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                        EffectivePolicyProtocolV1.encodeCanonicalBase64URL(
                            try privateKey.signature(for: Data()).rawRepresentation
                        )
                    )
                ),
            ]
        )
        envelope.signatures[0].signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            EffectivePolicyProtocolV1.encodeCanonicalBase64URL(
                try privateKey.signature(for: EffectivePolicyProtocolV1.buildSignedBytes(envelope))
                    .rawRepresentation
            )
        )
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: pinnedTrust,
            envelope: envelope
        )
        let lastKnownGood = try #require(state.lastKnownGood)
        return OfflinePolicyEvaluator(lastKnownGood: lastKnownGood)
    }

    private func rules(
        admission: PolicyAdmissionV1,
        allowed: [String] = [],
        required: [String] = [],
        prohibited: [String] = []
    ) -> EffectivePolicyRulesV1 {
        EffectivePolicyRulesV1(
            admission: admission,
            allowed: allowed,
            required: required,
            prohibited: prohibited
        )
    }
}
