import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Crash-durable storage for already-signed receipts. A retry uses precisely
/// the persisted envelope: it never changes the receipt ID, clock, or signature.
package final class DarwinVersionLockApplicationReceiptJournal:
  VersionLockApplicationReceiptJournal, Sendable
{
  package static let shared = DarwinVersionLockApplicationReceiptJournal()
  private static let recordName = "version-lock-application-receipts.v1"
  private static let temporaryName = ".version-lock-application-receipts.v1.tmp"
  private static let lockName = ".version-lock-application-receipts.v1.lock"
  private static let magic = Data("BMDMVLR1".utf8)
  private static let maximumPayloadBytes =
    Int(VersionLockVisibilityLimitsV1.receiptIngressBytes) * 4_096
  // Delivered receipts exist only to suppress a recent duplicate application.
  // Keep a small rolling window so pending receipts retain nearly the entire
  // journal budget and a long-lived endpoint cannot grow this file forever.
  private static let deliveredRetentionLimit = 32
  private static let processLock = Mutex(())

  private let storage: DarwinReportingJournalStorage
  private let onLock: (@Sendable (Int32) -> Void)?
  private let synchronize: @Sendable (Int32) -> Int32

  private init(
    directory: String = "/private/var/db/brewmdm",
    onLock: (@Sendable (Int32) -> Void)? = nil,
    synchronize: @escaping @Sendable (Int32) -> Int32 = Darwin.fsync
  ) {
    self.onLock = onLock
    self.synchronize = synchronize
    storage = DarwinReportingJournalStorage(
      directory: directory, owner: geteuid(), group: getegid(), maximumRecordBytes: Self.maximumPayloadBytes + 64,
      unavailable: AgentHTTPTransportError.transportFailed,
      invalidRecord: AgentHTTPTransportError.invalidResponse,
      overLimit: AgentHTTPTransportError.invalidResponse
    )
  }

  package convenience init(
    testDirectory: URL,
    onLock: (@Sendable (Int32) -> Void)? = nil,
    synchronize: @escaping @Sendable (Int32) -> Int32 = Darwin.fsync
  ) {
    self.init(directory: testDirectory.path, onLock: onLock, synchronize: synchronize)
  }

  package func enqueue(_ receipt: Data) throws -> Data? {
    let receiptID = try VersionLockProtocolV1.decodeReceipt(receipt).receiptId
    let incoming = VersionLockApplicationReceiptJournalEntry(receipt: receipt, delivered: false)
    return try withLock {
      var entries = try readEntries()
      if let existing = entries.first(where: { $0.receiptID == receiptID }) {
        guard existing.receipt == receipt else { throw AgentHTTPTransportError.invalidRequest }
        return existing.delivered ? nil : existing.receipt
      }
      if let index = entries.firstIndex(where: { $0.applicationKey == incoming.applicationKey }) {
        if entries[index].delivered { return nil }
        if entries[index].signingAuthorityKey == incoming.signingAuthorityKey {
          return entries[index].receipt
        }
        entries[index] = incoming
        try persist(entries)
        return receipt
      }
      entries.append(incoming)
      try persist(entries)
      return receipt
    }
  }

  package func pending() throws -> [Data] {
    try withLock { try readEntries().filter { !$0.delivered }.map(\.receipt) }
  }

  package func markDelivered(receiptID: String) throws {
    try withLock {
      var entries = try readEntries()
      guard let index = entries.firstIndex(where: { $0.receiptID == receiptID }),
        !entries[index].delivered
      else { return }
      var delivered = entries.remove(at: index)
      delivered.delivered = true
      entries.append(delivered)
      try persist(entries)
    }
  }

  package func retire(receiptID: String) throws {
    try withLock {
      var entries = try readEntries()
      guard let index = entries.firstIndex(where: { !$0.delivered && $0.receiptID == receiptID }) else { return }
      entries.remove(at: index)
      try persist(entries)
    }
  }

  private func withLock<Result: Sendable>(_ body: @Sendable () throws -> Result) throws -> Result {
    try Self.processLock.withLock { _ in
      try storage.withLock(named: Self.lockName, onLock: onLock) { _ in try body() }
    }
  }

  private func readEntries() throws -> [VersionLockApplicationReceiptJournalEntry] {
    try storage.withDirectory { directoryDescriptor in
      guard let bytes = try storage.readRecord(named: Self.recordName, in: directoryDescriptor) else { return [] }
      return try Self.decode(bytes)
    }
  }

  private func persist(_ entries: [VersionLockApplicationReceiptJournalEntry]) throws {
    let retainedEntries = Self.retainedEntries(entries)
    let bytes = try Self.encode(retainedEntries)
    try storage.withDirectory { directoryDescriptor in
      try storage.publish(
        bytes, as: Self.recordName, stagingAt: Self.temporaryName, in: directoryDescriptor, synchronize: synchronize
      ) {
        guard try Self.decode($0) == retainedEntries else {
          throw AgentHTTPTransportError.invalidResponse
        }
      }
      guard synchronize(directoryDescriptor) == 0 else {
        throw AgentHTTPTransportError.transportFailed
      }
    }
  }

  private static func retainedEntries(
    _ entries: [VersionLockApplicationReceiptJournalEntry]
  ) -> [VersionLockApplicationReceiptJournalEntry] {
    var deliveredRetained = 0
    return entries.reversed().filter { entry in
      if !entry.delivered { return true }
      guard deliveredRetained < deliveredRetentionLimit else { return false }
      deliveredRetained += 1
      return true
    }.reversed()
  }

  private static func encode(_ entries: [VersionLockApplicationReceiptJournalEntry]) throws -> Data
  {
    guard entries.allSatisfy({ (try? VersionLockProtocolV1.decodeReceipt($0.receipt)) != nil }),
      Set(entries.compactMap(\.receiptID)).count == entries.count,
      Set(entries.compactMap(\.applicationKey)).count == entries.count
    else { throw AgentHTTPTransportError.invalidRequest }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try encoder.encode(entries)
    guard payload.count <= maximumPayloadBytes, let length = UInt32(exactly: payload.count) else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    var body = magic
    for shift in stride(from: 24, through: 0, by: -8) {
      body.append(UInt8((length >> UInt32(shift)) & 0xff))
    }
    body.append(payload)
    body.append(contentsOf: SHA256.hash(data: body))
    return body
  }

  private static func decode(_ bytes: Data) throws -> [VersionLockApplicationReceiptJournalEntry] {
    let header = magic.count + MemoryLayout<UInt32>.size
    guard bytes.count >= header + SHA256.Digest.byteCount, bytes.prefix(magic.count) == magic else {
      throw AgentHTTPTransportError.invalidResponse
    }
    let body = bytes.dropLast(SHA256.Digest.byteCount)
    guard Data(SHA256.hash(data: body)) == bytes.suffix(SHA256.Digest.byteCount) else {
      throw AgentHTTPTransportError.invalidResponse
    }
    let length = body[magic.count..<header].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    guard Int(length) == body.count - header, length <= maximumPayloadBytes else {
      throw AgentHTTPTransportError.invalidResponse
    }
    let entries = try JSONDecoder().decode(
      [VersionLockApplicationReceiptJournalEntry].self, from: Data(body[header...]))
    guard try encode(entries) == bytes else { throw AgentHTTPTransportError.invalidResponse }
    return entries
  }
}
