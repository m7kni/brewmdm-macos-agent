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
        _ = PreauthorisedDeviceEnrollmentClient(
            origin: origin,
            signingKey: PublicSigningKey(),
            authorizer: PublicPreauthorisedAuthorizer(),
            unixSeconds: { 1_785_744_000 },
            idempotencyKey: { "public-api-idempotency" },
            transitionRecorder: PublicTransitionRecorder()
        )
        _ = EnrollmentTransportError.retryable(.completion)
        _ = EnrollmentTransportError.blocked(.activeNameConflict)
        _ = EnrollmentApprovalProvenance.organisationalAuthorisation
        _ = PreauthorisedEnrollmentRequestMode.reconcile
        _ = PreauthorisedEnrollmentError.repairRequired
        _ = PreauthorisedEnrollmentTransitionPhase.enrolled
        _ = try PreauthorisedEnrollmentTransitionRecord(
            phase: .approved,
            canonicalPayload: Data(#"{"approved":true}"#.utf8)
        )
    }
}

private struct PublicTransitionRecorder: PreauthorisedEnrollmentTransitionRecording {
    func commit(_: PreauthorisedEnrollmentTransitionRecord) throws {}
}

private struct PublicPreauthorisedAuthorizer: PreauthorisedEnrollmentRequestAuthorizing {
    func authorizeRequest(
        mode _: PreauthorisedEnrollmentRequestMode,
        instanceId _: String,
        authorizationId _: String,
        proposedDeviceName _: String,
        capability _: Data?
    ) async throws -> Data { Data() }

    func verifyResponse(_ response: Data) async throws -> Data { response }
}

private struct PublicSigningKey: DeviceIdentitySigningKey {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper

    func publicKeyX963() async throws -> Data { Data(repeating: 0, count: 65) }
    func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        Data(repeating: 0, count: 64)
    }
}
