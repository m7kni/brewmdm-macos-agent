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

  private static let productionDirectory = "/private/var/db/brewmdm"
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

  private let directory: String
  private let expectedOwnerID: uid_t
  private let expectedGroupID: gid_t

  private init() {
    directory = Self.productionDirectory
    expectedOwnerID = geteuid()
    expectedGroupID = getegid()
  }

  package init(testDirectory: URL) {
    directory = testDirectory.path
    expectedOwnerID = geteuid()
    expectedGroupID = getegid()
  }

  package func enqueue(
    _ acknowledgement: PolicyApplicationAcknowledgementV1
  ) throws -> PolicyApplicationAcknowledgementV1? {
    guard PolicyApplicationAcknowledgementProtocolV1.valid(acknowledgement) else {
      throw PolicyApplicationAcknowledgementDeliveryError.rejected
    }
    return try withExclusiveLock {
      var entries = try readEntries()
      if let existing = entries.first(where: {
        Self.sameOutcome($0.acknowledgement, acknowledgement)
      }) {
        return existing.delivered ? nil : existing.acknowledgement
      }
      entries.append(PolicyAcknowledgementEntry(
        acknowledgement: acknowledgement, delivered: false
      ))
      try persist(entries)
      return acknowledgement
    }
  }

  package func pending() throws -> [PolicyApplicationAcknowledgementV1] {
    try withExclusiveLock {
      try readEntries().filter { !$0.delivered }.map(\.acknowledgement)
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

  private func readEntries() throws -> [PolicyAcknowledgementEntry] {
    try withDirectory { directoryDescriptor in
      let descriptor = openat(
        directoryDescriptor,
        Self.recordName,
        O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
      )
      guard descriptor >= 0 else {
        if errno == ENOENT { return [] }
        throw PolicyApplicationAcknowledgementDeliveryError.unavailable
      }
      defer { _ = close(descriptor) }
      return try readEntries(from: descriptor)
    }
  }

  private func readEntries(from descriptor: Int32) throws -> [PolicyAcknowledgementEntry] {
    var status = stat()
    guard fstat(descriptor, &status) == 0,
      (status.st_mode & S_IFMT) == S_IFREG,
      status.st_uid == expectedOwnerID,
      status.st_gid == expectedGroupID,
      (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
      status.st_size > 0,
      status.st_size <= Self.maximumFileBytes
    else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }

    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: min(Self.maximumFileBytes, 64 * 1_024))
    while true {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      guard count >= 0 else {
        throw PolicyApplicationAcknowledgementDeliveryError.unavailable
      }
      if count == 0 { break }
      guard bytes.count <= Self.maximumFileBytes - count else {
        throw PolicyApplicationAcknowledgementDeliveryError.rejected
      }
      bytes.append(buffer, count: count)
    }
    return try Self.decode(bytes)
  }

  private func persist(_ allEntries: [PolicyAcknowledgementEntry]) throws {
    let entries = Self.retainedEntries(allEntries)
    let bytes = try Self.encode(entries)
    try withDirectory { directoryDescriptor in
      _ = unlinkat(directoryDescriptor, Self.temporaryName, 0)
      let descriptor = openat(
        directoryDescriptor,
        Self.temporaryName,
        O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
        S_IRUSR | S_IWUSR
      )
      guard descriptor >= 0 else {
        throw PolicyApplicationAcknowledgementDeliveryError.unavailable
      }
      var published = false
      defer {
        _ = close(descriptor)
        if !published { _ = unlinkat(directoryDescriptor, Self.temporaryName, 0) }
      }
      guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
        fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
      else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
      try bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
          let count = Darwin.write(
            descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset
          )
          guard count > 0 else {
            throw PolicyApplicationAcknowledgementDeliveryError.unavailable
          }
          offset += count
        }
      }
      guard fsync(descriptor) == 0 else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
      guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
      guard try readEntries(from: descriptor) == entries else {
        throw PolicyApplicationAcknowledgementDeliveryError.unavailable
      }
      guard fsync(directoryDescriptor) == 0 else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
      guard renameat(
        directoryDescriptor, Self.temporaryName,
        directoryDescriptor, Self.recordName
      ) == 0 else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
      published = true
      // The rename is the commit point; a later directory-sync error cannot
      // truthfully turn the visible replacement into an uncommitted write.
      _ = fsync(directoryDescriptor)
    }
  }

  private func withExclusiveLock<Result: Sendable>(
    _ body: @Sendable () throws -> Result
  ) throws -> Result {
    try Self.processLock.withLock { _ in
      try withExclusiveLockUnlocked(body)
    }
  }

  private func withExclusiveLockUnlocked<Result: Sendable>(
    _ body: @Sendable () throws -> Result
  ) throws -> Result {
    try withDirectory { directoryDescriptor in
      let descriptor = openat(
        directoryDescriptor,
        Self.lockName,
        O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
        S_IRUSR | S_IWUSR
      )
      guard descriptor >= 0 else {
        throw PolicyApplicationAcknowledgementDeliveryError.unavailable
      }
      defer { _ = close(descriptor) }
      var status = stat()
      guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
        fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
        fstat(descriptor, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_uid == expectedOwnerID,
        status.st_gid == expectedGroupID,
        (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
        flock(descriptor, LOCK_EX) == 0
      else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
      return try body()
    }
  }

  private func withDirectory<Result: Sendable>(_ body: (Int32) throws -> Result) throws -> Result {
    let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard descriptor >= 0 else {
      throw PolicyApplicationAcknowledgementDeliveryError.unavailable
    }
    defer { _ = close(descriptor) }
    var status = stat()
    guard fstat(descriptor, &status) == 0,
      (status.st_mode & S_IFMT) == S_IFDIR,
      status.st_uid == expectedOwnerID,
      status.st_gid == expectedGroupID,
      (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
    else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
    return try body(descriptor)
  }

  /// Drops the oldest delivered entries beyond the retention window and never
  /// an undelivered one.
  private static func retainedEntries(
    _ entries: [PolicyAcknowledgementEntry]
  ) -> [PolicyAcknowledgementEntry] {
    var deliveredRetained = 0
    return entries.reversed().filter { entry in
      if !entry.delivered { return true }
      guard deliveredRetained < deliveredRetentionLimit else { return false }
      deliveredRetained += 1
      return true
    }.reversed()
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
      guard PolicyApplicationAcknowledgementProtocolV1.valid(entry.acknowledgement),
        identifiers.insert(entry.acknowledgement.acknowledgementId).inserted
      else { return false }
      for previous in entries[..<index] where sameOutcome(
        previous.acknowledgement, entry.acknowledgement
      ) { return false }
    }
    return true
  }

  private static func sameOutcome(
    _ left: PolicyApplicationAcknowledgementV1,
    _ right: PolicyApplicationAcknowledgementV1
  ) -> Bool {
    left.effectiveRevision == right.effectiveRevision
      && left.outcome == right.outcome && left.reason == right.reason
  }
}
