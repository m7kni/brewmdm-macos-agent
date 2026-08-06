import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMEndpointUpdate

@Suite("Endpoint update test-root verification")
struct EndpointUpdateTestRootVerifierTests {
    @Test("accepts the signed manifest test vector while production verification stays disabled")
    func verifiesManifestWithTestRootOnly() throws {
        let manifest = try endpointUpdateTestVector().manifest
        let transport = try JSONEncoder().encode(manifest)

        #expect(EndpointUpdateTrustRootsV1.mode == "test-only")
        #expect(try !EndpointUpdateProtocolV1.verifyManifest(manifest))
        #expect(EndpointUpdateTestRootVerifier.verifyManifestTransport(transport) == manifest)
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
}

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
