import BrewMDMProtocol
import Foundation

@objc package protocol BrewMDMDaemonNoticesXPCProtocol: BrewMDMDaemonStatusXPCProtocol {
  func refreshNotices(reply: @escaping (Data?) -> Void)
  func reportNotice(_ handle: String, acknowledge: Bool, reply: @escaping (Data?) -> Void)
}

/// The local presentation, not an agent packet. No server IDs or device context.
package struct BrewMDMNoticeSnapshot: Codable, Sendable {
  package struct Message: Codable, Identifiable, Sendable {
    package let id: UUID
    package let title: String
    package let body: String
    package let deadlineText: String?
    package var receipt: BrewMDMNoticeReceiptState

    package init(handle: UUID, message: CompanionNoticesMessageV1) {
      id = handle
      title = message.title
      body = message.body
      deadlineText = message.deadlineText
      receipt = .init(displayed: message.displayed, acknowledged: message.acknowledged)
    }
  }

  package struct Operation: Codable, Sendable {
    package let action: CompanionNoticesOperationActionV1
    package let packageKind: CompanionNoticesPackageKindV1
    package let packageIdentity: String
    package let state: CompanionNoticesOperationStateV1
    package let notBefore: String?
    package let expiresAt: String

    init(_ operation: CompanionNoticesOperationV1) {
      action = operation.action
      packageKind = operation.packageKind
      packageIdentity = operation.packageIdentity
      state = operation.state
      notBefore = operation.notBefore
      expiresAt = operation.expiresAt
    }
  }

  package var messages: [Message]
  package let messagesTruncated: Bool
  package let osUpdateState: CompanionNoticesOSUpdateStateV1
  package let osUpdates: [CompanionNoticesOSUpdateV1]
  package let operations: [Operation]
  package let operationsTruncated: Bool

  package init(messages: [Message], packet: CompanionNoticesQueryResponseV1) {
    self.messages = messages
    messagesTruncated = packet.messagesTruncated
    osUpdateState = packet.pendingChanges.osUpdateState
    osUpdates = packet.pendingChanges.osUpdates
    operations = packet.pendingChanges.operations.map(Operation.init)
    operationsTruncated = packet.pendingChanges.operationsTruncated
  }
}

package struct BrewMDMNoticeReceiptState: Codable, Equatable, Sendable {
  package let displayed: Bool
  package let acknowledged: Bool

  package init(displayed: Bool, acknowledged: Bool) {
    self.displayed = displayed
    self.acknowledged = acknowledged
  }
}

package enum BrewMDMNoticeXPCPayload {
  private static let limit = Int(CompanionNoticesLimitsV1.responseBytes)

  package static func encode(_ payload: some Encodable) -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    guard let bytes = try? encoder.encode(payload), bytes.count <= limit else { return nil }
    return bytes
  }

  static func decode<Value: Decodable>(_ type: Value.Type, from bytes: Data?) -> Value? {
    guard let bytes, bytes.count <= limit else { return nil }
    return try? JSONDecoder().decode(type, from: bytes)
  }
}

package final class BrewMDMDaemonNoticePeer: @unchecked Sendable {
  private weak var connection: NSXPCConnection?
  package let localUser: CatalogueLocalMacOSUserV1

  init?(connection: NSXPCConnection, identity: BrewMDMTrustedPeerIdentity) {
    let uid = UInt64(identity.effectiveUserIdentifier)
    let session = Int64(identity.auditSessionIdentifier)
    guard (UInt64(CatalogueLimitsV1.localUserUIDMinimum)...UInt64(CatalogueLimitsV1.localUserUIDMaximum)).contains(uid),
          (Int64(CatalogueLimitsV1.localUserAuditSessionIDMinimum)...Int64(CatalogueLimitsV1.localUserAuditSessionIDMaximum)).contains(session)
    else { return nil }
    self.connection = connection
    localUser = .init(kind: "local-macos-user", uid: uid, auditSessionId: session)
  }

  // Call synchronously from an exported method; Foundation supplies the calling connection.
  func acceptsCurrentCall() -> Bool {
    guard let connection, let caller = NSXPCConnection.current(), caller === connection else { return false }
    return UInt64(caller.effectiveUserIdentifier) == localUser.uid
      && Int64(caller.auditSessionIdentifier) == localUser.auditSessionId
  }

  package func invalidate() {
    connection?.invalidate()
  }
}

package final class BrewMDMNoticeReply: @unchecked Sendable {
  private let reply: (Data?) -> Void

  init(_ reply: @escaping (Data?) -> Void) { self.reply = reply }

  package func send(_ data: Data?) { reply(data) }
}

package protocol BrewMDMDaemonNoticeServing: Sendable {
  func refresh(_ reply: BrewMDMNoticeReply)
  func report(_ handle: UUID, acknowledge: Bool, reply: BrewMDMNoticeReply)
  func close()
}

private final class BrewMDMNoticeConnectionActivity: @unchecked Sendable {
  private let lock = NSLock()
  private var active = true

  var isActive: Bool { lock.withLock { active } }
  func stop() { lock.withLock { active = false } }
}

/// A window pane owns this connection. Interruption is terminal, not a reconnect.
@MainActor
package final class BrewMDMNoticeConnection {
  private let connection: NSXPCConnection
  private let activity = BrewMDMNoticeConnectionActivity()
  private var onDisconnect: (@MainActor () -> Void)?
  private var pending: (id: UUID, continuation: CheckedContinuation<Data?, Never>)?

  init(
    machServiceName: BrewMDMDaemonStatusMachServiceName,
    daemonIdentity: BrewMDMCodeSigningIdentity,
    onDisconnect: @escaping @MainActor () -> Void
  ) {
    self.onDisconnect = onDisconnect
    connection = NSXPCConnection(machServiceName: machServiceName.rawValue)
    connection.remoteObjectInterface = NSXPCInterface(with: BrewMDMDaemonNoticesXPCProtocol.self)
    connection.setCodeSigningRequirement(daemonIdentity.designatedRequirement)
    connection.interruptionHandler = { [weak self, activity] in
      activity.stop()
      Task { @MainActor in self?.end(notify: true) }
    }
    connection.invalidationHandler = connection.interruptionHandler
    connection.activate()
  }

  package var isOpen: Bool { activity.isActive }

  package func refresh() async -> BrewMDMNoticeSnapshot? {
    let bytes = await exchange { proxy, reply in proxy.refreshNotices(reply: reply) }
    guard isOpen else { return nil }
    return BrewMDMNoticeXPCPayload.decode(BrewMDMNoticeSnapshot.self, from: bytes)
  }

  package func report(_ handle: UUID, acknowledge: Bool) async -> BrewMDMNoticeReceiptState? {
    let bytes = await exchange { proxy, reply in
      proxy.reportNotice(handle.uuidString, acknowledge: acknowledge, reply: reply)
    }
    guard isOpen else { return nil }
    return BrewMDMNoticeXPCPayload.decode(BrewMDMNoticeReceiptState.self, from: bytes)
  }

  private func exchange(
    _ send: (any BrewMDMDaemonNoticesXPCProtocol, @escaping (Data?) -> Void) -> Void
  ) async -> Data? {
    guard isOpen, pending == nil else { return nil }
    let id = UUID()
    return await withCheckedContinuation { continuation in
      pending = (id, continuation)
      guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self, activity] _ in
        activity.stop()
        Task { @MainActor in self?.end(notify: true) }
      }) as? any BrewMDMDaemonNoticesXPCProtocol else {
        end(notify: true)
        return
      }
      send(proxy) { [weak self] bytes in
        Task { @MainActor in self?.finish(id: id, bytes: bytes) }
      }
    }
  }

  private func finish(id: UUID, bytes: Data?) {
    guard let request = pending, request.id == id else { return }
    pending = nil
    request.continuation.resume(returning: isOpen ? bytes : nil)
  }

  package func close() { end(notify: false) }

  private func end(notify: Bool) {
    activity.stop()
    guard let callback = onDisconnect else { return }
    onDisconnect = nil
    let request = pending
    pending = nil
    connection.invalidate()
    if notify { callback() }
    request?.continuation.resume(returning: nil)
  }

  isolated deinit { connection.invalidate() }
}
