import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization

/// A descriptor-relative, crash-durable endpoint-reporting journal. The
/// acknowledgement is persisted before transport and its delivery bit is the
/// local dedup boundary for later idempotent policy refreshes.
package final class DarwinPolicyApplicationAcknowledgementJournal:
  PolicyApplicationAcknowledgementJournal, Sendable
{
  package static let shared = DarwinPolicyApplicationAcknowledgementJournal()
  package let backoff = PolicyAcknowledgementBackoff()

  private static let recordName = "policy-application-acknowledgements.v1"
  private static let temporaryName = ".policy-application-acknowledgements.v1.tmp"
  private static let lockName = ".policy-application-acknowledgements.v1.lock"
  private static let magic = Data("BMDMPAA1".utf8)
  private static let digestBytes = SHA256.Digest.byteCount
  // This is a local corruption/read-amplification guard, not a wire bound.
  private static let maximumPayloadBytes = Int(
    PolicyApplicationAcknowledgementLimitsV1.outerIngressBytes
  ) * 4_096
  private static let maximumFileBytes = magic.count + MemoryLayout<UInt32>.size
    + maximumPayloadBytes + digestBytes
  // Delivered entries only suppress a recent duplicate outcome. Keep a small
  // rolling window so pending entries retain nearly the whole payload budget
  // and a long-lived endpoint cannot grow this file until every write is refused.
  private static let deliveredRetentionLimit = 32
  private static let processLock = Mutex(())

  private let storage: DarwinReportingJournalStorage
  private let onLock: (@Sendable (Int32) -> Void)?

  private init(directory: String = "/private/var/db/brewmdm", onLock: (@Sendable (Int32) -> Void)? = nil) {
    self.onLock = onLock
    storage = DarwinReportingJournalStorage(
      directory: directory, owner: geteuid(), group: getegid(), maximumRecordBytes: Self.maximumFileBytes,
      unavailable: PolicyApplicationAcknowledgementDeliveryError.unavailable,
      invalidRecord: PolicyApplicationAcknowledgementDeliveryError.unavailable,
      overLimit: PolicyApplicationAcknowledgementDeliveryError.rejected
    )
  }

  package convenience init(testDirectory: URL, onLock: (@Sendable (Int32) -> Void)? = nil) {
    self.init(directory: testDirectory.path, onLock: onLock)
  }

  package func enqueue(_ report: PolicyAcknowledgementReport) throws -> PolicyAcknowledgementReport? {
    guard report.isValid else { throw PolicyApplicationAcknowledgementDeliveryError.rejected }
    return try withExclusiveLock {
      var entries = try readEntries()
      if let existing = entries.first(where: { $0.report.matchesOutcome(of: report) }) {
        return existing.delivered ? nil : existing.report
      }
      entries.append(PolicyAcknowledgementEntry(report: report))
      try persist(entries)
      return report
    }
  }

  package func pending() throws -> [PolicyAcknowledgementReport] {
    try withExclusiveLock {
      try readEntries().filter { !$0.delivered }.map(\.report)
    }
  }

  package func markDelivered(acknowledgementID: String) throws {
    try withExclusiveLock {
      var entries = try readEntries()
      guard let index = entries.firstIndex(where: {
        $0.acknowledgement.acknowledgementId == acknowledgementID
      }), !entries[index].delivered else { return }
      var delivered = entries.remove(at: index)
      delivered.delivered = true
      // Delivery order, not enqueue order, decides which entry leaves the window.
      entries.append(delivered)
      try persist(entries)
    }
  }

  package func retireStaleDelivery(acknowledgementID: String) throws {
    try withExclusiveLock {
      var entries = try readEntries()
      guard let index = entries.firstIndex(where: { $0.isPendingDelivery(acknowledgementID) }) else { return }
      entries.remove(at: index)
      try persist(entries)
    }
  }

  private func readEntries() throws -> [PolicyAcknowledgementEntry] {
    try storage.withDirectory { directoryDescriptor in
      guard let bytes = try storage.readRecord(named: Self.recordName, in: directoryDescriptor) else { return [] }
      return try Self.decode(bytes)
    }
  }

  private func persist(_ allEntries: [PolicyAcknowledgementEntry]) throws {
    let entries = Self.retainedEntries(allEntries)
    let bytes = try Self.encode(entries)
    try storage.withDirectory { directoryDescriptor in
      try storage.publish(bytes, as: Self.recordName, stagingAt: Self.temporaryName, in: directoryDescriptor) {
        guard try Self.decode($0) == entries else {
          throw PolicyApplicationAcknowledgementDeliveryError.unavailable
        }
      }
      // The rename is the commit point; a later directory-sync error cannot
      // truthfully turn the visible replacement into an uncommitted write.
      _ = fsync(directoryDescriptor)
    }
  }

  private func withExclusiveLock<Result: Sendable>(
    _ body: @Sendable () throws -> Result
  ) throws -> Result {
    try Self.processLock.withLock { _ in
      try storage.withLock(named: Self.lockName, onLock: onLock) { _ in try body() }
    }
  }

  /// Drops the oldest delivered entries beyond the retention window and never
  /// an undelivered one.
  private static func retainedEntries(
    _ entries: [PolicyAcknowledgementEntry]
  ) -> [PolicyAcknowledgementEntry] {
    var deliveredRetained = 0
    var retained: [PolicyAcknowledgementEntry] = Array(
      entries.reversed().filter { entry in
        if !entry.delivered { return true }
        guard deliveredRetained < deliveredRetentionLimit else { return false }
        deliveredRetained += 1
        return true
      }.reversed()
    )
    // The payload cap stays the bound: delivery IDs make entries larger, so the
    // count window alone can exceed it. Drop the oldest delivered entries until
    // the encoded journal fits; an undelivered entry is never dropped.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    while let size = try? encoder.encode(retained).count, size > maximumPayloadBytes,
      let oldest = retained.firstIndex(where: \.delivered)
    {
      retained.remove(at: oldest)
    }
    return retained
  }

  private static func encode(_ entries: [PolicyAcknowledgementEntry]) throws -> Data {
    guard valid(entries) else {
      throw PolicyApplicationAcknowledgementDeliveryError.rejected
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try encoder.encode(entries)
    guard payload.count <= maximumPayloadBytes,
      let length = UInt32(exactly: payload.count)
    else { throw PolicyApplicationAcknowledgementDeliveryError.rejected }
    var body = magic
    body.append(UInt8((length >> 24) & 0xff))
    body.append(UInt8((length >> 16) & 0xff))
    body.append(UInt8((length >> 8) & 0xff))
    body.append(UInt8(length & 0xff))
    body.append(payload)
    var framed = body
    framed.append(contentsOf: SHA256.hash(data: body))
    return framed
  }

  private static func decode(_ bytes: Data) throws -> [PolicyAcknowledgementEntry] {
    let headerBytes = magic.count + MemoryLayout<UInt32>.size
    guard bytes.count >= headerBytes + digestBytes,
      bytes.prefix(magic.count) == magic
    else { throw PolicyApplicationAcknowledgementDeliveryError.rejected }
    let digestOffset = bytes.count - digestBytes
    let body = bytes.prefix(digestOffset)
    guard Data(SHA256.hash(data: body)) == bytes.suffix(digestBytes) else {
      throw PolicyApplicationAcknowledgementDeliveryError.rejected
    }
    let offset = magic.count
    let length = UInt32(bytes[offset]) << 24
      | UInt32(bytes[offset + 1]) << 16
      | UInt32(bytes[offset + 2]) << 8
      | UInt32(bytes[offset + 3])
    guard length <= maximumPayloadBytes,
      Int(length) == digestOffset - headerBytes
    else { throw PolicyApplicationAcknowledgementDeliveryError.rejected }
    let payload = Data(bytes[headerBytes..<digestOffset])
    let entries = try JSONDecoder().decode([PolicyAcknowledgementEntry].self, from: payload)
    guard valid(entries) else {
      throw PolicyApplicationAcknowledgementDeliveryError.rejected
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard try encoder.encode(entries) == payload else {
      throw PolicyApplicationAcknowledgementDeliveryError.rejected
    }
    return entries
  }

  private static func valid(_ entries: [PolicyAcknowledgementEntry]) -> Bool {
    var identifiers = Set<String>()
    for (index, entry) in entries.enumerated() {
      let report = entry.report
      guard report.isValid, identifiers.insert(entry.acknowledgement.acknowledgementId).inserted else {
        return false
      }
      for previous in entries[..<index] where previous.report.matchesOutcome(of: report) { return false }
    }
    return true
  }
}
