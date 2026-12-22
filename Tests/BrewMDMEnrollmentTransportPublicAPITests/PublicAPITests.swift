import BrewMDMDeviceIdentity
import BrewMDMEnrollmentTransport
import Foundation
import Testing

@Suite("enrollment transport public API")
struct PublicAPITests {
    @Test("the library product is consumable without testable import")
    func publicSurface() throws {
        let origin = try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk")))
        let client = InteractiveDeviceEnrollmentClient(
            origin: origin,
            signingKey: PublicSigningKey(),
            unixSeconds: { 1_785_744_000 },
            idempotencyKey: { "public-api-idempotency" }
        )

        _ = client
        _ = EnrollmentTransportError.retryable(.completion)
        _ = EnrollmentTransportError.blocked(.activeNameConflict)
        _ = EnrollmentApprovalProvenance.organisationalAuthorisation
    }
}

private struct PublicSigningKey: DeviceIdentitySigningKey {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper

    func publicKeyX963() async throws -> Data { Data(repeating: 0, count: 65) }
    func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        Data(repeating: 0, count: 64)
    }
}
