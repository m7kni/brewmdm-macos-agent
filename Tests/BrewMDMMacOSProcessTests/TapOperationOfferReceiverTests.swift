import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("tap operation offer receiver")
struct TapOperationOfferReceiverTests {
    @Test("a valid offer retains the complete public tap identity")
    func retainsTapOfferFields() throws {
        let offer = try tapOffer()
        let received = try receiver().receive(JSONEncoder().encode(offer))

        #expect(received.tap.name == "acme/tools")
        #expect(received.tap.gitRemoteURL == "https://github.com/acme/homebrew-tools")
        #expect(received.tap.connectionTrust == tapConnectionTrustV1)
        #expect(received.tap.credentialHandoff == tapCredentialHandoffV1)
    }

    @Test("a correctly digested offer for another device is refused before execution")
    func rejectsMismatchedTargetBinding() throws {
        let offer = try tapOffer(targetBinding: .init(
            endpointId: "99999999-0000-4000-8000-000000000001",
            deviceKeyId: binding.deviceKeyId,
            deviceKeyFingerprint: binding.deviceKeyFingerprint,
            authorityVersion: binding.authorityVersion
        ))

        #expect(throws: TapOperationOfferReceiverError.invalidOffer) {
            try receiver().receive(JSONEncoder().encode(offer))
        }
    }

    @Test("an offer whose authenticated digest was changed is refused before execution")
    func rejectsMismatchedOfferDigest() throws {
        var offer = try tapOffer()
        offer.offerDigest = digest(0xFF)

        #expect(throws: TapOperationOfferReceiverError.invalidOffer) {
            try receiver().receive(JSONEncoder().encode(offer))
        }
    }

    private var binding: TargetBindingV1 {
        TargetBindingV1(
            endpointId: "30000000-0000-4000-8000-000000000001",
            deviceKeyId: "40000000-0000-4000-8000-000000000001",
            deviceKeyFingerprint: digest(0x22),
            authorityVersion: 1
        )
    }

    private func receiver() -> TapOperationOfferReceiver {
        TapOperationOfferReceiver(expectedTargetBinding: binding, now: { 10 })
    }

    private func tapOffer(targetBinding: TargetBindingV1? = nil) throws -> TapOperationOfferV1 {
        try buildTapOperationOfferV1(.init(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            requestDigest: digest(0x11),
            targetBinding: targetBinding ?? binding,
            tap: .init(
                name: "acme/tools",
                gitRemoteURL: "https://github.com/acme/homebrew-tools"
            ),
            policyIdentity: .init(
                effectiveRevision: 1,
                authenticatedEnvelopeDigest: digest(0x33)
            ),
            offeredAt: 9,
            leaseExpiresAt: 11
        ))
    }

    private func digest(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }
}
