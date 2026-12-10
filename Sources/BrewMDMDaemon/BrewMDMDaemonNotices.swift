import BrewMDMDeviceIdentity
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation

/// Owns the lookup from local handles back to server message IDs. No notice text is persisted.
package actor BrewMDMDaemonNotices: BrewMDMDaemonNoticeProviding {
  private struct Entry {
    let serverID: String
    let expiresAt: Date
  }

  private struct Peer: Hashable {
    let uid: UInt64
    let auditSession: Int64

    init(_ user: BrewMDMLocalMacOSUser) {
      uid = user.uid
      auditSession = user.auditSessionID
    }
  }

  private let readBinding: @Sendable () async throws -> BrewMDMEnrollmentBinding
  private let query: @Sendable (BrewMDMEnrollmentBinding, CatalogueLocalMacOSUserV1) async throws
    -> CompanionNoticesQueryResponseV1
  private let report: @Sendable (BrewMDMEnrollmentBinding, CompanionNoticesReceiptRequestV1) async throws
    -> CompanionNoticesReceiptV1
  private let now: @Sendable () -> Date
  private var binding: BrewMDMEnrollmentBinding?
  private var handles: [Peer: [UUID: Entry]] = [:]
  private var busy = false

  init(
    readBinding: @escaping @Sendable () async throws -> BrewMDMEnrollmentBinding,
    query: @escaping @Sendable (BrewMDMEnrollmentBinding, CatalogueLocalMacOSUserV1) async throws
      -> CompanionNoticesQueryResponseV1,
    report: @escaping @Sendable (BrewMDMEnrollmentBinding, CompanionNoticesReceiptRequestV1) async throws
      -> CompanionNoticesReceiptV1,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.readBinding = readBinding
    self.query = query
    self.report = report
    self.now = now
  }

  package init(custodian: BrewMDMEnrollmentCustodian) {
    self.init(
      readBinding: { try await custodian.verifiedReportingContext().binding },
      query: { binding, user in
        try await Self.withTransport(custodian: custodian, binding: binding) {
          try await $0.queryCompanionNotices(for: user, credential: $1)
        }
      },
      report: { binding, request in
        try await Self.withTransport(custodian: custodian, binding: binding) {
          try await $0.reportCompanionNotice(request, credential: $1)
        }
      }
    )
  }

  package func noticePayload(for user: BrewMDMLocalMacOSUser) async -> Data? {
    guard !busy else { return nil }
    busy = true
    defer { busy = false }
    guard let current = await currentBinding() else { return nil }
    let peer = Peer(user)
    do {
      let packet = try await query(current, Self.wireUser(user))
      guard await currentBinding() == current else { return nil }
      let snapshot = project(packet, for: peer)
      return try JSONEncoder().encode(snapshot)
    } catch {
      _ = await currentBinding()
      return nil
    }
  }

  package func noticeReceiptPayload(_ handle: UUID, acknowledge: Bool, for user: BrewMDMLocalMacOSUser) async -> Data? {
    guard !busy else { return nil }
    busy = true
    defer { busy = false }
    guard let current = await currentBinding(),
          let entry = handles[Peer(user)]?[handle], entry.expiresAt > now() else { return nil }
    let request = CompanionNoticesReceiptRequestV1(
      schemaVersion: CompanionNoticesLimitsV1.formatVersion, messageId: entry.serverID,
      event: acknowledge ? .acknowledged : .displayed, localUser: Self.wireUser(user)
    )
    do {
      let receipt = try await report(current, request)
      // CP accepts an in-flight report past expiry. Do not restore the expired row.
      guard await currentBinding() == current, entry.expiresAt > now(),
            receipt.messageId == entry.serverID, !acknowledge || receipt.acknowledgedAt != nil else { return nil }
      return try JSONEncoder().encode(BrewMDMNoticeReceipt(handle: handle, acknowledged: receipt.acknowledgedAt != nil))
    } catch {
      _ = await currentBinding()
      return nil
    }
  }

  private func currentBinding() async -> BrewMDMEnrollmentBinding? {
    let current = try? await readBinding()
    if current != binding {
      handles.removeAll()
      binding = current
    }
    return current
  }

  private func project(_ packet: CompanionNoticesQueryResponseV1, for peer: Peer) -> BrewMDMNoticeSnapshot {
    let instant = now()
    let previous = handles[peer] ?? [:]
    var seen: Set<String> = []
    var selected: [UUID: Entry] = [:]
    let messages = packet.messages.compactMap { wire -> BrewMDMNoticeSnapshot.Message? in
      guard let expiry = Self.expiry(wire.expiresAt), expiry > instant,
            seen.insert(wire.id).inserted else { return nil }
      let handle = previous.first { $0.value.serverID == wire.id }?.key ?? UUID()
      selected[handle] = Entry(serverID: wire.id, expiresAt: expiry)
      return .init(handle: handle, wire: wire, expiry: expiry)
    }
    handles = handles.mapValues { $0.filter { $0.value.expiresAt > instant } }.filter { !$0.value.isEmpty }
    if handles[peer] == nil, handles.count >= Int(CompanionNoticesLimitsV1.localUsersPerDevice) {
      // Bound local state without exposing one login's handles to another.
      if let evicted = handles.keys.first { handles.removeValue(forKey: evicted) }
    }
    handles[peer] = selected.isEmpty ? nil : selected
    return .init(messages: messages, wire: packet)
  }

  // The wire decoder has already validated the UTC Gregorian value and fraction.
  private static func expiry(_ value: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    guard let whole = formatter.date(from: String(value.prefix(19)) + "Z") else { return nil }
    guard value.count > 20 else { return whole }
    let fraction = String(value.dropFirst(19).dropLast())
    return Double("0" + fraction).map { whole.addingTimeInterval($0) }
  }

  private static func wireUser(_ user: BrewMDMLocalMacOSUser) -> CatalogueLocalMacOSUserV1 {
    .init(uid: user.uid, auditSessionId: user.auditSessionID)
  }

  private static func withTransport<Value: Sendable>(
    custodian: BrewMDMEnrollmentCustodian, binding: BrewMDMEnrollmentBinding,
    use: (URLSessionAgentHTTPTransport, DeviceSessionCredential) async throws -> Value
  ) async throws -> Value {
    guard let origin = URL(string: binding.origin) else { throw AgentHTTPTransportError.invalidOrigin }
    let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
    let credential = try await custodian.acquireNoticeSession(for: binding)
    do {
      return try await use(transport, credential)
    } catch AgentOperationAuthenticationError.unauthorized {
      await custodian.invalidateSession(rejectedCredential: credential)
      throw AgentOperationAuthenticationError.unauthorized
    }
  }
}
