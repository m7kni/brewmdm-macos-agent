import BrewMDMProtocol
import Foundation

package protocol BrewMDMCompanionNoticesRequesting: Sendable {
  func companionNotices() async throws -> CompanionNoticesQueryResponseV1
  func reportCompanionNotice(_ id: String, event: CompanionNoticesReceiptEventV1) async throws
}

public protocol BrewMDMCompanionNoticesServing: Sendable {
  func notices(for user: BrewMDMLocalMacOSUser) async throws -> Data
  func reportNotice(
    _ id: String, event: CompanionNoticesReceiptEventV1, for user: BrewMDMLocalMacOSUser
  )
    async throws -> Data
}

package protocol BrewMDMPendingNativeUpdatesRequesting: Sendable {
  func pendingNativeUpdates() async throws -> PendingNativeUpdatesResponseV1
}

package protocol BrewMDMPendingNativeUpdatesServing: Sendable {
  func pendingNativeUpdates() async throws -> Data
}

package enum BrewMDMCompanionNoticePayload {
  /// A successful acknowledgement must confirm this message and this event.
  package static func validateReceipt(
    _ payload: Data, id: String, event: CompanionNoticesReceiptEventV1
  ) throws {
    let receipt = try CompanionNoticesProtocolV1.decodeReceiptResponse(payload).receipt
    guard receipt.messageId == id,
      event != .acknowledged || receipt.acknowledgedAt != nil
    else { throw BrewMDMDaemonStatusClientError.invalidReply }
  }
}
