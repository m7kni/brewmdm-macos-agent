import BrewMDMProtocol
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
        let floors = InMemoryEndpointUpdateRollbackFloorStore()
        let stager = EndpointUpdateStager(
            store: store,
            rollbackFloorStore: floors,
            verifier: EndpointUpdateTestRootSignatureVerifier(),
            target: EndpointUpdateTarget(
                packageIdentifier: fixture.manifest.packageIdentifier,
                developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                agentVersion: fixture.manifest.releaseVersion,
                macOSVersion: fixture.manifest.compatibility.minimumMacOSVersion,
                channel: fixture.manifest.channel,
                rolloutRing: fixture.manifest.rolloutRing
            ),
            now: { fixture.manifest.issuedAt + 1 }
        )

        let current = try stager.stage(
            manifestTransport: manifestTransport,
            packageData: packageData
        )
        #expect(current.manifest == fixture.manifest)
        #expect(try floors.current() == fixture.manifest.rollbackFloor)

        let rollbackAuthorization = try stager.verifyRollbackDirective(
            directiveTransport,
            from: fixture.manifest
        )
        let rollbackAdmission = try stager.admit(manifestTransport: rollbackManifestTransport)
        let rolledBack = try stager.stage(
            rollbackAdmission,
            packageData: rollbackPackageData,
            rollbackAuthorization: rollbackAuthorization
        )
        #expect(rolledBack.manifest == fixture.rollbackManifest)
        #expect(try floors.current() == fixture.manifest.rollbackFloor)

        #expect(
            throws: EndpointUpdateStagingError.rollbackFloor,
            performing: {
                try stager.stage(
                    manifestTransport: rollbackManifestTransport,
                    packageData: rollbackPackageData
                )
            }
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

    @Test("rejects the signed test rollback without linking the test verifier")
    func rejectsTestRollbackDirective() throws {
        let directive = try endpointUpdateTestVector().rollbackDirective
        let transport = try JSONEncoder().encode(directive)

        #expect(try !EndpointUpdateProtocolV1.verifyRollbackDirective(directive))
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

private func endpointUpdateActiveStagingFixture() throws -> EndpointUpdateActiveStagingFixture {
    try JSONDecoder().decode(EndpointUpdateActiveStagingFixture.self, from: Data(#"""
    {
      "packageBase64": "QnJld01ETSBzdGFnaW5nIHBhY2thZ2UgMC4zLjBcbg==",
      "manifest": {
        "schemaId": "urn:brewmdm:protocol:endpoint-update-manifest:v1",
        "protocolVersion": 1,
        "projectTrustRootId": "brewmdm-staging-project-release-2026-08-v1",
        "packageIdentifier": "uk.brewmdm.agent",
        "developerTeamIdentifier": "D3CJ67Z95V",
        "compatibility": {
          "minimumAgentVersion": "0.2.0",
          "maximumAgentVersion": "0.3.0",
          "minimumMacOSVersion": "26.0",
          "maximumMacOSVersion": "27.99"
        },
        "channel": "stable",
        "rolloutRing": "canary",
        "issuedAt": 1786089600,
        "expiresAt": 1786694400,
        "manifestId": "0a0b0c0d-0e0f-4011-8012-131415161718",
        "releaseVersion": "0.3.0",
        "packageSizeBytes": 31,
        "packageSha256": "pgK8k9q4cSVXyQ7Ku8lYYAH4WTvM3tyfoq0HTVaAa1w",
        "rollbackFloor": 300,
        "signature": "DZSNX_ZM13stURaWuGiVQGdplthUK0ofx-5NmBEnVXAIfsvpVPxbH3dZJWo-qxKEN4Iz7lZ_ck3xBGknx-ne6g"
      },
      "rollbackPackageBase64": "QnJld01ETSBzdGFnaW5nIHBhY2thZ2UgMC4yLjlcbg==",
      "rollbackManifest": {
        "schemaId": "urn:brewmdm:protocol:endpoint-update-manifest:v1",
        "protocolVersion": 1,
        "projectTrustRootId": "brewmdm-staging-project-release-2026-08-v1",
        "packageIdentifier": "uk.brewmdm.agent",
        "developerTeamIdentifier": "D3CJ67Z95V",
        "compatibility": {
          "minimumAgentVersion": "0.2.0",
          "maximumAgentVersion": "0.3.0",
          "minimumMacOSVersion": "26.0",
          "maximumMacOSVersion": "27.99"
        },
        "channel": "stable",
        "rolloutRing": "canary",
        "issuedAt": 1786089600,
        "expiresAt": 1786694400,
        "manifestId": "2a2b2c2d-2e2f-4011-8012-131415161718",
        "releaseVersion": "0.2.9",
        "packageSizeBytes": 31,
        "packageSha256": "HAQ_NY1Tmsb_HyRASwTuEBkv-oGf8gbbM7U2HjG-X90",
        "rollbackFloor": 299,
        "signature": "YgwQtJ4GEtihYgYFeWm0kFuyJ5EkaJJbVj31DIiuAepETf15rncSIrR1NjGWZcJo1xi82OCF1wGyd7AholOrEw"
      },
      "rollbackDirective": {
        "schemaId": "urn:brewmdm:protocol:rollback-directive:v1",
        "protocolVersion": 1,
        "directiveId": "1a1b1c1d-1e1f-4011-8012-131415161718",
        "rollbackTrustRootId": "brewmdm-staging-rollback-2026-08-v1",
        "fromManifestDigest": "57C423mu1CJ7yJAOFBDOOnEFMQRH_LyS9qwPq4JwVtM",
        "toManifestDigest": "HFI-1mN2yYgPzy4LriRDOlpcUSaIJy7CF-d_t6L88XI",
        "rollbackFloor": 300,
        "issuedAt": 1786089700,
        "expiresAt": 1786694400,
        "signature": "Tj39mT-WMyNO2_GI5gIaVnBpGjfh1Dd4vq1IU75frvBKcvv2ZFfdXHGuWV1SROpCfgv1dewcAFCOJotRHWREaw"
      },
      "rollbackDirectiveProjectReleaseSignature": "qLteL0o1YGGBhu9r9VWIGogxcq3cgMqQD8CVu3Hdh2JqQwkewm9yhTbJq98p9EfYFbK5yKUJ06YsZ__8HjDcVg"
    }
    """#.utf8))
}

private struct EndpointUpdateActiveStagingFixture: Decodable {
    let packageBase64: String
    let manifest: EndpointUpdateManifestV1
    let rollbackPackageBase64: String
    let rollbackManifest: EndpointUpdateManifestV1
    let rollbackDirective: RollbackDirectiveV1
    let rollbackDirectiveProjectReleaseSignature: String
}
