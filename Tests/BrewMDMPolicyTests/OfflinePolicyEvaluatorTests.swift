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
                for: PolicyPackageEvaluationInputV2(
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
                for: PolicyPackageEvaluationInputV2(
                    kind: .formula,
                    identity: identity,
                    isLocalPath: false
                )
            ) == .admitted
        )
        #expect(
            evaluator.admission(
                for: PolicyPackageEvaluationInputV2(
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
                for: PolicyPackageEvaluationInputV2(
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
        let input = PolicyEvaluationInputV2(
            formulae: ["homebrew/core/git", "homebrew/core/wget"],
            casks: [],
            requestedFormulae: ["homebrew/core/wget"],
            requestedCasks: [],
            containsLocalPathInstall: false
        )

        #expect(
            evaluator.evaluate(input) == .evaluated(
                PolicyEvaluationResultV2(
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
                    PolicyPackageEvaluationInputV2(
                        kind: .formula,
                        identity: "homebrew/core/app",
                        isLocalPath: false
                    ),
                    PolicyPackageEvaluationInputV2(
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
            PolicyPackageEvaluationInputV2(
                kind: .formula,
                identity: "homebrew/core/git",
                isLocalPath: true
            ),
            PolicyPackageEvaluationInputV2(
                kind: .formula,
                identity: nil,
                isLocalPath: false
            ),
            PolicyPackageEvaluationInputV2(
                kind: .formula,
                identity: "../local.rb",
                isLocalPath: false
            ),
        ] {
            #expect(evaluator.admission(for: input) == .denied)
        }

        #expect(
            evaluator.evaluate(
                PolicyEvaluationInputV2(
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
                PolicyEvaluationInputV2(
                    formulae: ["not-a-canonical-identity"],
                    casks: [],
                    requestedFormulae: [],
                    requestedCasks: [],
                    containsLocalPathInstall: false
                )
            ) == .denied
        )
    }

    @Test("candidate-only policy terms do not reject an unrelated effective-policy evaluation")
    func candidateOnlyTermsAreIgnoredOutsideCandidateEvaluation() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"],
            forbiddenPackages: [
                .init(kind: .formula, identity: "homebrew/core/wget"),
            ],
            allowedTaps: ["homebrew/core"]
        )

        #expect(
            evaluator.evaluate(
                PolicyEvaluationInputV2(
                    formulae: ["homebrew/core/git"],
                    casks: [],
                    requestedFormulae: [],
                    requestedCasks: [],
                    containsLocalPathInstall: false
                )
            ) == .evaluated(
                PolicyEvaluationResultV2(
                    prohibitedFormulae: [], prohibitedCasks: [],
                    missingRequiredFormulae: [], missingRequiredCasks: [],
                    deniedFormulae: [], deniedCasks: [], localPathInstallDenied: false
                )
            )
        )
    }

    @Test("compound SPDX OR admits when one operand is permitted and AND refuses when one is forbidden")
    func compoundSPDXEvaluation() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"]
        )

        let orEvidence = candidateEvidence(expression: "Apache-2.0 OR GPL-3.0-only")
        let andEvidence = candidateEvidence(expression: "Apache-2.0 AND GPL-3.0-only")

        #expect(evaluator.evaluateCandidate(orEvidence).blocksAdmission == false)
        #expect(evaluator.evaluateCandidate(orEvidence).directFinding == .permitted)
        #expect(evaluator.evaluateCandidate(andEvidence).blocksAdmission == true)
        #expect(evaluator.evaluateCandidate(andEvidence).directFinding == .forbiddenLicence)
    }

    @Test("unknown candidate licence evidence is a visible non-blocking coverage gap")
    func unknownLicenceEvidence() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"]
        )
        let evaluation = evaluator.evaluateCandidate(candidateEvidence(expression: nil))

        #expect(evaluation.blocksAdmission == false)
        #expect(evaluation.directFinding == .unknown)
        #expect(evaluation.coverageComplete == false)
    }

    @Test("a null licence leaves other findings intact")
    func partialLicenceEvidence() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"]
        )
        let dependency = "homebrew/core/zlib"
        var evidence = candidateEvidence(expression: "GPL-3.0-only")
        evidence.packages.append(.init(
            package: .init(kind: .formula, identity: dependency),
            direct: false, closureDepth: 1, licenceExpression: nil
        ))

        let direct = evaluator.evaluateCandidate(evidence)
        #expect(direct.directFinding == .forbiddenLicence)
        #expect(direct.closureFindings == [.init(identity: dependency, finding: .unknown)])
        #expect(!direct.coverageComplete)
        #expect(direct.blocksAdmission)

        evidence.packages[0].licenceExpression = nil
        evidence.packages[1].licenceExpression = "GPL-3.0-only"
        let transitive = evaluator.evaluateCandidate(evidence)
        #expect(transitive.directFinding == .unknown)
        #expect(transitive.closureFindings == [.init(identity: dependency, finding: .forbiddenLicence)])
        #expect(!transitive.coverageComplete)
        #expect(!transitive.blocksAdmission)
    }

    @Test("dependency licence violations are reported but do not block the direct candidate")
    func dependencyViolationDoesNotBlock() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenLicences: ["GPL-3.0-only"]
        )
        let candidate = InstallCandidatePackageReferenceV1(
            kind: .formula, identity: "homebrew/core/app"
        )
        let evidence = InstallCandidateLicenceEvidenceV1(
            observationId: "50000000-0000-4000-8000-000000000001",
            collectedAt: "2026-08-12T01:02:03.000Z",
            candidate: candidate,
            closureComplete: true,
            packages: [
                .init(package: candidate, direct: true, closureDepth: 0, licenceExpression: "MIT"),
                .init(
                    package: .init(kind: .formula, identity: "homebrew/core/dependency"),
                    direct: false, closureDepth: 1, licenceExpression: "GPL-3.0-only"
                ),
            ]
        )

        let evaluation = evaluator.evaluateCandidate(evidence)
        #expect(evaluation.blocksAdmission == false)
        #expect(evaluation.directFinding == .permitted)
        #expect(evaluation.closureFindings == [
            .init(identity: "homebrew/core/dependency", finding: .forbiddenLicence),
        ])
    }

    @Test("forbidden package and allowed tap are independent admission conditions")
    func packageAndTapAdmission() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            forbiddenPackages: [
                .init(kind: .formula, identity: "allowed/tap/blocked"),
            ],
            allowedTaps: ["allowed/tap"]
        )

        #expect(evaluator.admission(for: package("allowed/tap/ok")) == .admitted)
        #expect(evaluator.admission(for: package("allowed/tap/blocked")) == .denied)
        #expect(evaluator.admission(for: package("different/tap/ok")) == .denied)
    }

    @Test("absent and empty allowed-tap terms are unrestricted")
    func emptyAllowedTapsAreUnrestricted() throws {
        for taps in [[String]?.none, []] {
            let evaluator = try makeEvaluator(
                formulae: rules(admission: .open),
                casks: rules(admission: .open),
                allowedTaps: taps
            )
            #expect(evaluator.admission(for: package("any/tap/example")) == .admitted)
        }
    }

    @Test("tap authority is an exact independent policy check")
    func tapAuthorityIsExact() throws {
        let evaluator = try makeEvaluator(
            formulae: rules(admission: .open),
            casks: rules(admission: .open),
            allowedTaps: ["acme/tools"]
        )

        #expect(evaluator.allowsTap("acme/tools"))
        #expect(!evaluator.allowsTap("acme/other"))
        #expect(!evaluator.allowsTap("acme/tools/extra"))
    }

    private func makeEvaluator(
        formulae: EffectivePolicyRulesV2,
        casks: EffectivePolicyRulesV2,
        forbiddenLicences: [EffectivePolicyEnvelopeV2SpdxLicenceIdentifier]? = nil,
        forbiddenPackages: [EffectivePolicyEnvelopeV2PackageReference]? = nil,
        allowedTaps: [EffectivePolicyEnvelopeV2TapIdentity]? = nil
    ) throws -> OfflinePolicyEvaluator {
        let payload = EffectivePolicyPayloadV2(
            formulae: formulae,
            casks: casks,
            forbiddenLicences: forbiddenLicences,
            forbiddenPackages: forbiddenPackages,
            allowedTaps: allowedTaps
        )
        let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
        let privateKey = P256.Signing.PrivateKey()
        let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            privateKey.publicKey.x963Representation
        )
        let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
        let pinnedTrust = PolicyPinnedTrustV2(
            instanceId: "10000000-0000-4000-8000-000000000001",
            deviceId: "20000000-0000-4000-8000-000000000002",
            policyKeyEpoch: 7,
            policyRootPublicKey: publicKey,
            policyRootFingerprint: fingerprint
        )
        var envelope = EffectivePolicyEnvelopeV2(
            instanceId: pinnedTrust.instanceId,
            deviceId: pinnedTrust.deviceId,
            baselineRevision: 11,
            effectiveRevision: 13,
            signingKeyEpoch: pinnedTrust.policyKeyEpoch,
            issuedAt: 1_800_000_000,
            payload: payload,
            canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: payloadBytes))
            ),
            canonicalPayloadLength: UInt64(payloadBytes.count),
            signatures: [
                EffectivePolicySignatureV2(
                    epoch: pinnedTrust.policyKeyEpoch,
                    signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                            try privateKey.signature(for: Data()).rawRepresentation
                        )
                    )
                ),
            ]
        )
        envelope.signatures[0].signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
                try privateKey.signature(for: EffectivePolicyProtocolV2.buildSignedBytes(envelope))
                    .rawRepresentation
            )
        )
        let state = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: pinnedTrust,
            envelope: envelope
        )
        let lastKnownGood = try #require(state.lastKnownGood)
        return try OfflinePolicyEvaluator(lastKnownGood: lastKnownGood)
    }

    private func rules(
        admission: PolicyAdmissionV2,
        allowed: [String] = [],
        required: [String] = [],
        prohibited: [String] = []
    ) -> EffectivePolicyRulesV2 {
        EffectivePolicyRulesV2(
            admission: admission,
            allowed: allowed,
            required: required,
            prohibited: prohibited
        )
    }

    private func package(_ identity: String) -> PolicyPackageEvaluationInputV2 {
        PolicyPackageEvaluationInputV2(kind: .formula, identity: identity, isLocalPath: false)
    }

    private func candidateEvidence(expression: String?) -> InstallCandidateLicenceEvidenceV1 {
        let candidate = InstallCandidatePackageReferenceV1(
            kind: .formula, identity: "homebrew/core/example"
        )
        return InstallCandidateLicenceEvidenceV1(
            observationId: "50000000-0000-4000-8000-000000000001",
            collectedAt: "2026-08-12T01:02:03.000Z",
            candidate: candidate,
            closureComplete: expression != nil,
            packages: [
                .init(
                    package: candidate,
                    direct: true,
                    closureDepth: 0,
                    licenceExpression: expression
                ),
            ]
        )
    }
}
