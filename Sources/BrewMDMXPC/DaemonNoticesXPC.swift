import BrewMDMProtocol
import Foundation

/// Display data only. Message handles are local to the daemon, signed binding and audit session.
package struct BrewMDMNoticeSnapshot: Codable, Equatable, Sendable {
  package struct Message: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let title: String
    package let body: String
    package let deadlineText: String?
    package let expiresAt: Date
    package var displayed: Bool
    package var acknowledged: Bool

    package init(handle: UUID, wire: CompanionNoticesMessageV1, expiry: Date) {
      id = handle
      title = wire.title
      body = wire.body
      deadlineText = wire.deadlineText
      expiresAt = expiry
      displayed = wire.displayed
      acknowledged = wire.acknowledged
    }
  }

  package struct Operation: Codable, Equatable, Sendable {
    package let action: CompanionNoticesOperationActionV1
    package let packageKind: CompanionNoticesPackageKindV1
    package let packageIdentity: String
    package let state: CompanionNoticesOperationStateV1
    package let notBefore: String?
    package let expiresAt: String

    init(_ wire: CompanionNoticesOperationV1) {
      action = wire.action
      packageKind = wire.packageKind
      packageIdentity = wire.packageIdentity
      state = wire.state
      notBefore = wire.notBefore
      expiresAt = wire.expiresAt
    }
  }

  package var messages: [Message]
  package let messagesTruncated: Bool
  package let osUpdateState: CompanionNoticesOSUpdateStateV1
  package let osUpdates: [CompanionNoticesOSUpdateV1]
  package let operations: [Operation]
  package let operationsTruncated: Bool

  package init(messages: [Message], wire: CompanionNoticesQueryResponseV1) {
    self.messages = messages
    messagesTruncated = wire.messagesTruncated
    osUpdateState = wire.pendingChanges.osUpdateState
    osUpdates = wire.pendingChanges.osUpdates
    operations = wire.pendingChanges.operations.map(Operation.init)
    operationsTruncated = wire.pendingChanges.operationsTruncated
  }
}

package struct BrewMDMNoticeReceipt: Codable, Equatable, Sendable {
  package let handle: UUID
  package let acknowledged: Bool

  package init(handle: UUID, acknowledged: Bool) {
    self.handle = handle
    self.acknowledged = acknowledged
  }
}

package protocol BrewMDMNoticeRequesting: Sendable {
  func notices() async throws -> BrewMDMNoticeSnapshot
  func noticeReceipt(_ handle: UUID, acknowledge: Bool) async throws -> BrewMDMNoticeReceipt
}

public protocol BrewMDMDaemonNoticeProviding: Sendable {
  // These payloads belong only to the existing authenticated companion connection.
  func noticePayload(for user: BrewMDMLocalMacOSUser) async -> Data?
  func noticeReceiptPayload(_ handle: UUID, acknowledge: Bool, for user: BrewMDMLocalMacOSUser) async -> Data?
}
