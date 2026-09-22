import BrewMDMProtocol

/// Product-owned response-signing roots layered over the protocol's generated
/// baseline. The stage signer is deliberately available only to the test
/// variant; production remains empty until a separately authorised production
/// signer exists.
package enum BrewMDMPackagedEnrollmentResponseSigningRoots {
    package static let production: [EnrollmentResponseSigningRootV1] =
        EnrollmentResponseSigningRootsV1.productionRoots

    #if BREWMDM_BUILD_VARIANT_TEST
    package static let test: [EnrollmentResponseSigningRootV1] =
        EnrollmentResponseSigningRootsV1.testOnlyRoots + [
            EnrollmentResponseSigningRootV1(
                epoch: 1,
                eligibility: "test-only",
                publicKey:
                    "BMb3NFDW8w9t9K9GROxOwcHNmSHx3JiZAkjMS-rFEePWSlxQzQO2XNZjBTeci2kWasXeeanlPUfVZUiVvZOz6Ao"
            )
        ]
    #endif
}
