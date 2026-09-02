import BrewMDMProtocol
#if BREWMDM_BUILD_VARIANT_TEST
import BrewMDMProtocolTestTrust
#endif
import Foundation
import Testing
@testable import BrewMDMEndpointUpdate

#if BREWMDM_BUILD_VARIANT_TEST
@Suite("Endpoint update test-root verification")
struct EndpointUpdateTestRootVerifierTests {
    @Test("accepts the signed manifest test vector while production verification stays disabled")
    func verifiesManifestWithTestRootOnly() throws {
        let manifest = try endpointUpdateTestVector().manifest
        let transport = try JSONEncoder().encode(manifest)

        #expect(try !EndpointUpdateProtocolV1.verifyManifest(manifest))
        #expect(EndpointUpdateTestRootVerifier.verifyManifestTransport(transport) == manifest)
        #expect(EndpointUpdateProductionRootVerifier.verifyManifestTransport(transport) == nil)
    }

    @Test("each verifier reports the lineage it actually accepts")
    func reportsItsOwnTrustLineage() throws {
        // The daemon logs this at startup, and it is the only signal that would
        // have named macos-agent#47 outright: everything else in the system --
        // the receipt, the linked modules, the agent build record -- reports the
        // requested variant rather than the compiled one.
        #expect(EndpointUpdateTestRootSignatureVerifier().trustLineage == .testOnly)
        #expect(EndpointUpdateProductionRootSignatureVerifier().trustLineage == .production)

        // The lineage and the roots a verifier will consult must be the same
        // fact, not two facts that happen to agree.
        let manifest = try endpointUpdateTestVector().manifest
        #expect(
            EndpointUpdateTestRootSignatureVerifier()
                .carriesProjectReleaseRoot(manifest.projectTrustRootId)
        )
        #expect(
            !EndpointUpdateProductionRootSignatureVerifier()
                .carriesProjectReleaseRoot(manifest.projectTrustRootId)
        )
    }

    @Test("rejects malformed and tampered manifest transports")
    func rejectsMalformedAndTamperedManifests() throws {
        var tampered = try endpointUpdateTestVector().manifest
        tampered.packageSha256 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

        #expect(EndpointUpdateTestRootVerifier.verifyManifestTransport(Data("not-json".utf8)) == nil)
        #expect(
            EndpointUpdateTestRootVerifier.verifyManifestTransport(
                try JSONEncoder().encode(tampered)
            ) == nil
        )
    }

    @Test("accepts the signed rollback test vector while production verification stays disabled")
    func verifiesRollbackDirectiveWithTestRootOnly() throws {
        let directive = try endpointUpdateTestVector().rollbackDirective
        let transport = try JSONEncoder().encode(directive)

        #expect(try !EndpointUpdateProtocolV1.verifyRollbackDirective(directive))
        #expect(
            EndpointUpdateTestRootVerifier.verifyRollbackDirectiveTransport(transport) == directive
        )
        #expect(
            EndpointUpdateProductionRootVerifier.verifyRollbackDirectiveTransport(transport) == nil
        )
    }

    @Test("rejects a rollback directive with a substituted signature")
    func rejectsTamperedRollbackDirective() throws {
        var directive = try endpointUpdateTestVector().rollbackDirective
        directive.signature = "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVQ"

        #expect(
            EndpointUpdateTestRootVerifier.verifyRollbackDirectiveTransport(
                try JSONEncoder().encode(directive)
            ) == nil
        )
    }

    @Test("accepts a signed manifest with server-assigned channel and rollout ring")
    func admitsServerAssignedChannelAndRolloutRing() throws {
        let fixture = try endpointUpdateActiveStagingFixture()
        let packageData = try #require(Data(base64Encoded: fixture.packageBase64))
        let stager = EndpointUpdateStager(
            store: InMemoryEndpointUpdateStore(),
            verifier: EndpointUpdateTestRootSignatureVerifier(),
            target: EndpointUpdateTarget(
                packageIdentifier: fixture.manifest.packageIdentifier,
                developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                agentVersion: fixture.manifest.releaseVersion,
                macOSVersion: fixture.manifest.compatibility.minimumMacOSVersion
            ),
            now: { fixture.manifest.issuedAt + 1 }
        )

        let staged = try stager.stage(
            manifestTransport: try JSONEncoder().encode(fixture.manifest),
            packageData: packageData
        )

        #expect(staged.manifest == fixture.manifest)
    }

    @Test("proves signed staging update and rollback through the real floor while keeping roots separate")
    func provesStagingUpdateAndRollbackEndToEnd() throws {
        let fixture = try endpointUpdateActiveStagingFixture()
        let packageData = try #require(Data(base64Encoded: fixture.packageBase64))
        let rollbackPackageData = try #require(Data(base64Encoded: fixture.rollbackPackageBase64))
        let manifestTransport = try JSONEncoder().encode(fixture.manifest)
        let rollbackManifestTransport = try JSONEncoder().encode(fixture.rollbackManifest)
        let directiveTransport = try JSONEncoder().encode(fixture.rollbackDirective)

        #expect(EndpointUpdateTestRootVerifier.verifyManifestTransport(manifestTransport) == fixture.manifest)
        #expect(EndpointUpdateTestRootVerifier.verifyManifestTransport(rollbackManifestTransport) == fixture.rollbackManifest)
        #expect(EndpointUpdateProductionRootVerifier.verifyManifestTransport(manifestTransport) == nil)
        #expect(EndpointUpdateTestRootVerifier.verifyRollbackDirectiveTransport(directiveTransport) == fixture.rollbackDirective)
        #expect(EndpointUpdateProductionRootVerifier.verifyRollbackDirectiveTransport(directiveTransport) == nil)

        var releaseSignedDirective = fixture.rollbackDirective
        releaseSignedDirective.signature = fixture.rollbackDirectiveProjectReleaseSignature
        #expect(
            EndpointUpdateTestRootVerifier.verifyRollbackDirectiveTransport(
                try JSONEncoder().encode(releaseSignedDirective)
            ) == nil
        )

        let store = InMemoryEndpointUpdateStore()
        let stager = EndpointUpdateStager(
            store: store,
            verifier: EndpointUpdateTestRootSignatureVerifier(),
            target: EndpointUpdateTarget(
                packageIdentifier: fixture.manifest.packageIdentifier,
                developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                agentVersion: fixture.manifest.releaseVersion,
                macOSVersion: fixture.manifest.compatibility.minimumMacOSVersion
            ),
            now: { fixture.manifest.issuedAt + 1 }
        )

        let current = try stager.stage(
            manifestTransport: manifestTransport,
            packageData: packageData
        )
        #expect(current.manifest == fixture.manifest)

        let rollbackAuthorization = try stager.verifyRollbackDirective(
            directiveTransport,
            from: fixture.manifest
        )
        let rollbackAdmission = try stager.admit(
            manifestTransport: rollbackManifestTransport,
            rollbackAuthorization: rollbackAuthorization
        )
        let rolledBack = try stager.stage(
            rollbackAdmission,
            packageData: rollbackPackageData,
            rollbackAuthorization: rollbackAuthorization
        )
        #expect(rolledBack.manifest == fixture.rollbackManifest)

        #expect(
            try stager.stage(
                manifestTransport: rollbackManifestTransport,
                packageData: rollbackPackageData
            ).manifest == fixture.rollbackManifest
        )
    }
}
#else
@Suite("Endpoint update production-root verification")
struct EndpointUpdateProductionRootVerifierTests {
    @Test("rejects the signed test vector without linking the test verifier")
    func rejectsTestManifest() throws {
        let manifest = try endpointUpdateTestVector().manifest
        let transport = try JSONEncoder().encode(manifest)

        #expect(try !EndpointUpdateProtocolV1.verifyManifest(manifest))
        #expect(EndpointUpdateProductionRootVerifier.verifyManifestTransport(transport) == nil)
    }

    @Test("decodes the signed test rollback fixture")
    func decodesTestRollbackDirectiveFixture() throws {
        _ = try endpointUpdateTestVector().rollbackDirective
    }

    @Test("encodes the signed test rollback fixture")
    func encodesTestRollbackDirectiveFixture() throws {
        let directive = try endpointUpdateTestVector().rollbackDirective
        _ = try JSONEncoder().encode(directive)
    }

    @Test("direct verification rejects the signed test rollback")
    func rejectsTestRollbackDirectiveDirectly() throws {
        let directive = try endpointUpdateTestVector().rollbackDirective

        #expect(try !EndpointUpdateProtocolV1.verifyRollbackDirective(directive))
    }

    @Test("transport verification rejects the signed test rollback without linking the test verifier")
    func rejectsTestRollbackDirectiveTransport() throws {
        let directive = try endpointUpdateTestVector().rollbackDirective
        let transport = try JSONEncoder().encode(directive)

        #expect(EndpointUpdateProductionRootVerifier.verifyRollbackDirectiveTransport(transport) == nil)
    }
}
#endif

func endpointUpdateTestVector() throws -> EndpointUpdateFixture {
    try JSONDecoder().decode(EndpointUpdateFixture.self, from: Data("""
    {
      "manifest": {
        "schemaId": "urn:brewmdm:protocol:endpoint-update-manifest:v1",
        "protocolVersion": 1,
        "manifestId": "0a0b0c0d-0e0f-4011-8012-131415161718",
        "projectTrustRootId": "brewmdm-project-release-v1",
        "packageIdentifier": "io.brewmdm.agent",
        "developerTeamIdentifier": "ABCDE12345",
        "releaseVersion": "0.2.0",
        "packageSizeBytes": 1048576,
        "packageSha256": "MzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM",
        "compatibility": {
          "minimumAgentVersion": "0.2.0",
          "maximumAgentVersion": "0.2.99",
          "minimumMacOSVersion": "26.0",
          "maximumMacOSVersion": "27.99"
        },
        "channel": "stable",
        "rolloutRing": "canary",
        "rollbackFloor": 200,
        "issuedAt": 1775347200,
        "expiresAt": 1775952000,
        "signature": "sZPoCyRhHc22FWVEeccHr6OFvJTKqsd-g8J-kGmbKqFPpH2HEp1I4rOQzMXlidcCq8T7gSk2EK5-hKiqKk7i8g"
      },
      "rollbackDirective": {
        "schemaId": "urn:brewmdm:protocol:rollback-directive:v1",
        "protocolVersion": 1,
        "directiveId": "1a1b1c1d-1e1f-4011-8012-131415161718",
        "rollbackTrustRootId": "brewmdm-project-rollback-v1",
        "fromManifestDigest": "cMAf6xkXavfIYvFWJ7D3pO2MOM7SfQrF1TaPWz4PESU",
        "toManifestDigest": "zl-TSgZGk7XkvXh8P4LzTM-Pm5XiFDjv8u3a6-W3pqY",
        "rollbackFloor": 200,
        "issuedAt": 1775347300,
        "expiresAt": 1775952000,
        "signature": "mDWt7QYYhaARhziWF9ZABjFKH9VSZYlqZGGISPUCx0ZPZ0u_XQ8Hmw_B40MkPcJaQ1RrwANSNzPr40fP5d24xQ"
      }
    }
    """.utf8))
}

struct EndpointUpdateFixture: Decodable {
    let manifest: EndpointUpdateManifestV1
    let rollbackDirective: RollbackDirectiveV1
}

#if BREWMDM_BUILD_VARIANT_TEST
private func endpointUpdateActiveStagingFixture() throws -> EndpointUpdatePublishedTestFixtureV1 {
    try EndpointUpdatePublishedTestVectorsV1.endpointUpdateV1()
}
#endif
