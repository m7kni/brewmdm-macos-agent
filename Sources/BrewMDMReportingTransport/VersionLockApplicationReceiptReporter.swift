import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation
import OSLog

package protocol VersionLockApplicationReceiptTransport: Sendable {
  func versionLockApplicationReceipt(body: Data, credential: DeviceSessionCredential) async throws
    -> AgentHTTPResponse
}

package protocol VersionLockApplicationReceiptJournal: Sendable {
  func enqueue(_ receipt: Data) async throws -> Data?
  func pending() async throws -> [Data]
  func markDelivered(receiptID: String) async throws
  /// Remove a pending envelope without counting it as a successful application report.
  func retire(receiptID: String) async throws
}

package actor InMemoryVersionLockApplicationReceiptJournal: VersionLockApplicationReceiptJournal {
  private var records: [VersionLockApplicationReceiptJournalEntry]

  package init(records: [Data] = []) {
    self.records = records.map { .init(receipt: $0, delivered: false) }
  }

  package func enqueue(_ receipt: Data) throws -> Data? {
    let decoded = try VersionLockProtocolV1.decodeReceipt(receipt)
    if let existing = records.first(where: { $0.receiptID == decoded.receiptId }) {
      guard existing.receipt == receipt else { throw AgentHTTPTransportError.invalidRequest }
      return existing.delivered ? nil : existing.receipt
    }
    let incoming = VersionLockApplicationReceiptJournalEntry(receipt: receipt, delivered: false)
    if let index = records.firstIndex(where: { $0.applicationKey == incoming.applicationKey }) {
      if records[index].delivered { return nil }
      if records[index].signingAuthorityKey == incoming.signingAuthorityKey {
        return records[index].receipt
      }
      records[index] = incoming
      return receipt
    }
    records.append(incoming)
    return receipt
  }

  package func pending() throws -> [Data] { records.filter { !$0.delivered }.map(\.receipt) }

  package func markDelivered(receiptID: String) {
    guard let index = records.firstIndex(where: { $0.receiptID == receiptID }) else { return }
    records[index].delivered = true
  }

  package func retire(receiptID: String) {
    records.removeAll { !$0.delivered && $0.receiptID == receiptID }
  }
}

package struct VersionLockApplicationReceiptJournalEntry: Codable, Equatable, Sendable {
  package let receipt: Data
  package var delivered: Bool

  package init(receipt: Data, delivered: Bool) {
    self.receipt = receipt
    self.delivered = delivered
  }

  package var receiptID: String? { try? VersionLockProtocolV1.decodeReceipt(receipt).receiptId }
  package var applicationKey: String? {
    guard let decoded = try? VersionLockProtocolV1.decodeReceipt(receipt) else { return nil }
    return versionLockReceiptApplicationKey(decoded)
  }
  package var signingAuthorityKey: String? {
    guard let decoded = try? VersionLockProtocolV1.decodeReceipt(receipt) else { return nil }
    return versionLockReceiptSigningAuthorityKey(decoded)
  }
}

private func versionLockReceiptApplicationKey(
  _ receipt: VersionLockApplicationReceiptV1
) -> String {
  [
    receipt.instanceId, receipt.deviceId, String(receipt.effectiveRevision),
    receipt.manifestDigest, receipt.outcome.rawValue,
  ].joined(separator: "\u{0}")
}

private func versionLockReceiptSigningAuthorityKey(
  _ receipt: VersionLockApplicationReceiptV1
) -> String {
  [
    receipt.deviceKeyId, receipt.deviceKeyFingerprint,
    String(receipt.deviceAuthorityVersion),
  ].joined(separator: "\u{0}")
}

package enum VersionLockApplicationReceiptDeliveryLogEvent: String, Equatable, Sendable {
  case delivered = "version-lock-application-receipt-delivered"
  case refused = "version-lock-application-receipt-refused"
  case failed = "version-lock-application-receipt-failed"
}

package struct VersionLockReceiptIdentity: Sendable {
  package let instanceID: String
  package let deviceID: String
  package let keyID: String
  package let keyFingerprint: Data
  package let deviceAuthorityVersion: UInt64

  package init(
    instanceID: String, deviceID: String, keyID: String, keyFingerprint: Data,
    deviceAuthorityVersion: UInt64
  ) throws {
    let placeholder = VersionLockApplicationReceiptV1(
      instanceId: instanceID, deviceId: deviceID, deviceKeyId: keyID,
      deviceKeyFingerprint: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(keyFingerprint),
      deviceAuthorityVersion: deviceAuthorityVersion,
      receiptId: "00000000-0000-4000-8000-000000000001", effectiveRevision: 1,
      manifestDigest: String(repeating: "a", count: 64), outcome: .applied,
      occurredAt: "2026-09-06T12:00:00Z",
      signature: .init(value: Self.placeholderSignature)
    )
    _ = try VersionLockProtocolV1.buildReceiptSignedBytes(placeholder)
    self.instanceID = instanceID
    self.deviceID = deviceID
    self.keyID = keyID
    self.keyFingerprint = keyFingerprint
    self.deviceAuthorityVersion = deviceAuthorityVersion
  }

  package static let placeholderSignature = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
    Data(repeating: 0, count: 31) + Data([1]) + Data(repeating: 0, count: 31) + Data([1])
  )
}

package struct VersionLockApplicationReceiptReporter: Sendable {
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any VersionLockApplicationReceiptTransport
  private let journal: any VersionLockApplicationReceiptJournal
  private let identity: VersionLockReceiptIdentity
  private let signingKey: any DeviceIdentitySigningKey
  private let now: @Sendable () -> Date
  private let receiptID: @Sendable () -> String
  private let logger: @Sendable (VersionLockApplicationReceiptDeliveryLogEvent) -> Void

  package init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any VersionLockApplicationReceiptTransport,
    journal: any VersionLockApplicationReceiptJournal,
    identity: VersionLockReceiptIdentity,
    signingKey: any DeviceIdentitySigningKey,
    now: @escaping @Sendable () -> Date = Date.init,
    receiptID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
    logger: @escaping @Sendable (VersionLockApplicationReceiptDeliveryLogEvent) -> Void = { event in
      Logger(subsystem: "brewmdm", category: "version-lock-application-receipt")
        .info("\(event.rawValue, privacy: .public)")
    }
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.journal = journal
    self.identity = identity
    self.signingKey = signingKey
    self.now = now
    self.receiptID = receiptID
    self.logger = logger
  }

  package func recordAndDeliver(
    assignment: VersionLockAssignmentV1, outcome: VersionLockOutcomeV1, reason: String?
  ) async {
    let receipt: Data
    do {
      receipt = try await makeReceipt(assignment: assignment, outcome: outcome, reason: reason)
    } catch {
      logger(.failed)
      return
    }
    do {
      guard let pending = try await journal.enqueue(receipt) else { return }
      await deliver(pending)
    } catch {
      logger(.failed)
    }
  }

  package func flushPending() async {
    let pending: [Data]
    do {
      pending = try await journal.pending()
    } catch {
      logger(.failed)
      return
    }
    for receipt in pending {
      if Task.isCancelled { return }
      await deliver(receipt)
    }
  }

  private func makeReceipt(
    assignment: VersionLockAssignmentV1, outcome: VersionLockOutcomeV1, reason: String?
  ) async throws -> Data {
    var receipt = VersionLockApplicationReceiptV1(
      instanceId: identity.instanceID, deviceId: identity.deviceID, deviceKeyId: identity.keyID,
      deviceKeyFingerprint: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        identity.keyFingerprint),
      deviceAuthorityVersion: identity.deviceAuthorityVersion, receiptId: receiptID(),
      effectiveRevision: assignment.effectiveRevision, manifestDigest: assignment.manifestDigest,
      outcome: outcome, reason: reason, occurredAt: Self.timestamp(now()),
      signature: .init(value: VersionLockReceiptIdentity.placeholderSignature)
    )
    let signed = try VersionLockProtocolV1.buildReceiptSignedBytes(receipt)
    receipt.signature.value = try Self.canonicalLowS(
      await signingKey.sign(signed, purpose: .versionLockApplicationReceiptV1)
    )
    let data = try Self.encode(receipt)
    _ = try VersionLockProtocolV1.decodeReceipt(data)
    return data
  }

  private func deliver(_ receipt: Data) async {
    let decoded: VersionLockApplicationReceiptV1
    do {
      decoded = try VersionLockProtocolV1.decodeReceipt(receipt)
    } catch {
      logger(.failed)
      return
    }
    do {
      try Task.checkCancellation()
      let sameDevice = decoded.instanceId == identity.instanceID && decoded.deviceId == identity.deviceID
      // The shared journal may already contain work from a newer binding than this reporter's.
      if sameDevice, decoded.deviceAuthorityVersion > identity.deviceAuthorityVersion { return }
      guard sameDevice, decoded.deviceAuthorityVersion == identity.deviceAuthorityVersion,
        decoded.deviceKeyId == identity.keyID,
        decoded.deviceKeyFingerprint == DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
          identity.keyFingerprint)
      else {
        try await journal.retire(receiptID: decoded.receiptId)
        logger(.refused)
        return
      }

      var credential = try await sessionAcquirer.acquireSession()
      try Task.checkCancellation()
      var response = try await transport.versionLockApplicationReceipt(
        body: receipt, credential: credential)
      try Task.checkCancellation()
      if response.statusCode == 401 {
        await sessionAcquirer.invalidateSession(rejectedCredential: credential)
        credential = try await sessionAcquirer.acquireSession()
        try Task.checkCancellation()
        response = try await transport.versionLockApplicationReceipt(body: receipt, credential: credential)
        try Task.checkCancellation()
      }
      // The route uses the same 401 for a rejected bearer and a stale signing authority.
      // Stop after the refreshed bearer is refused rather than clearing a good session on every flush.
      if [400, 401, 409].contains(response.statusCode) {
        try await journal.retire(receiptID: decoded.receiptId)
        logger(.refused)
        return
      }
      guard response.statusCode == 200, Self.validResponse(response) else {
        logger(.refused)
        return
      }
      try await journal.markDelivered(receiptID: decoded.receiptId)
      logger(.delivered)
    } catch {
      logger(.failed)
    }
  }

  private static func encode(_ receipt: VersionLockApplicationReceiptV1) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(receipt)
    guard data.count <= Int(VersionLockVisibilityLimitsV1.receiptIngressBytes) else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    return data
  }

  private static func validResponse(_ response: AgentHTTPResponse) -> Bool {
    guard response.contentType == "application/json", response.contentEncoding == nil,
      response.cacheControl == "no-store",
      response.body.count <= Int(VersionLockVisibilityLimitsV1.receiptIngressBytes),
      let value = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
      Set(value.keys) == ["status", "receivedAt"],
      let status = value["status"] as? String, ["committed", "replayed"].contains(status),
      let receivedAt = value["receivedAt"] as? String,
      receivedAt.range(of: VersionLockVisibilityPatternsV1.timestamp, options: .regularExpression)
        != nil
    else { return false }
    return true
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
  }

  package static func subtract(_ larger: Data, _ smaller: Data) -> Data {
    let left = Array(larger)
    let right = Array(smaller)
    precondition(left.count == right.count)
    var output = Array(repeating: UInt8(0), count: left.count)
    var borrow = 0
    for index in left.indices.reversed() {
      var value = Int(left[index]) - Int(right[index]) - borrow
      if value < 0 {
        value += 256
        borrow = 1
      } else {
        borrow = 0
      }
      output[index] = UInt8(value)
    }
    precondition(borrow == 0)
    return Data(output)
  }

  private static func canonicalLowS(_ signature: Data) throws -> String {
    guard signature.count == Int(VersionLockVisibilityLimitsV1.signatureBytes) else {
      throw DeviceIdentityError.signingFailed
    }
    let order = Data([
      0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
      0xff, 0xbc, 0xe6, 0xfa, 0xad, 0xa7, 0x17, 0x9e, 0x84, 0xf3, 0xb9, 0xca, 0xc2, 0xfc, 0x63,
      0x25, 0x51,
    ])
    let halfOrder = Data([
      0x7f, 0xff, 0xff, 0xff, 0x80, 0x00, 0x00, 0x00, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
      0xff, 0xde, 0x73, 0x7d, 0x56, 0xd3, 0x8b, 0xcf, 0x42, 0x79, 0xdc, 0xe5, 0x61, 0x7e, 0x31,
      0x92, 0xa8,
    ])
    let componentR = Data(signature.prefix(32))
    let componentS = Data(signature.suffix(32))
    guard componentR.contains(where: { $0 != 0 }), componentS.contains(where: { $0 != 0 }),
      componentR.lexicographicallyPrecedes(order), componentS.lexicographicallyPrecedes(order)
    else {
      throw DeviceIdentityError.signingFailed
    }
    let normalized =
      halfOrder.lexicographicallyPrecedes(componentS)
      ? subtract(order, componentS) : componentS
    return DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(componentR + normalized)
  }
}
