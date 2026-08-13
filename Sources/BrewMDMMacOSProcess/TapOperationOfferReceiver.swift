import BrewMDMProtocol
import Foundation

// Decodes the public tap-operation offer at the process boundary.  It has no
// transport or execution responsibility; callers receive only an offer whose
// protocol digest, target binding, and lease were accepted.
package enum TapOperationOfferReceiverError: Error, Equatable, Sendable {
    case invalidOffer
}

package struct TapOperationOfferReceiver: Sendable {
    private let expectedTargetBinding: TargetBindingV1
    private let now: @Sendable () -> UInt64

    package init(
        expectedTargetBinding: TargetBindingV1,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.expectedTargetBinding = expectedTargetBinding
        self.now = now
    }

    package func receive(_ bytes: Data) throws -> TapOperationOfferV1 {
        do {
            let offer = try decodeTapOperationOfferV1(bytes)
            guard offer.targetBinding == expectedTargetBinding,
                  offer.leaseExpiresAt > now()
            else {
                throw TapOperationOfferReceiverError.invalidOffer
            }
            return offer
        } catch let error as TapOperationOfferReceiverError {
            throw error
        } catch {
            throw TapOperationOfferReceiverError.invalidOffer
        }
    }
}
