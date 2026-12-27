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
  private static let directory = "/private/var/db/brewmdm"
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

  private let directory: String
  private let onLock: (@Sendable (Int32) -> Void)?
  private let owner: uid_t
  private let group: gid_t
  private let synchronize: @Sendable (Int32) -> Int32

  private init() {
    onLock = nil
    directory = Self.directory
    owner = geteuid()
    group = getegid()
    synchronize = Darwin.fsync
  }
  package init(
    testDirectory: URL,
    onLock: (@Sendable (Int32) -> Void)? = nil,
    synchronize: @escaping @Sendable (Int32) -> Int32 = Darwin.fsync
  ) {
    directory = testDirectory.path
    owner = geteuid()
    group = getegid()
    self.onLock = onLock
    self.synchronize = synchronize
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
      try withLockUnlocked(body)
    }
  }

  private func withLockUnlocked<Result: Sendable>(_ body: @Sendable () throws -> Result) throws -> Result {
    try withDirectory { directoryDescriptor in
      let descriptor = openat(
        directoryDescriptor, Self.lockName,
        O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH, S_IRUSR | S_IWUSR)
      guard descriptor >= 0 else { throw AgentHTTPTransportError.transportFailed }
      defer { _ = close(descriptor) }
      var status = stat()
      guard fchown(descriptor, owner, group) == 0, fchmod(descriptor, S_IRUSR | S_IWUSR) == 0,
        fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
        status.st_uid == owner, status.st_gid == group,
        (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
        flock(descriptor, LOCK_EX) == 0
      else { throw AgentHTTPTransportError.transportFailed }
      defer { _ = flock(descriptor, LOCK_UN) }
      onLock?(descriptor)
      return try body()
    }
  }

  private func withDirectory<Result: Sendable>(_ body: (Int32) throws -> Result) throws -> Result {
    let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard descriptor >= 0 else { throw AgentHTTPTransportError.transportFailed }
    defer { _ = close(descriptor) }
    var status = stat()
    guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR,
      status.st_uid == owner, status.st_gid == group,
      (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
    else { throw AgentHTTPTransportError.transportFailed }
    return try body(descriptor)
  }

  private func readEntries() throws -> [VersionLockApplicationReceiptJournalEntry] {
    try withDirectory { directoryDescriptor in
      let descriptor = openat(
        directoryDescriptor, Self.recordName,
        O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
      guard descriptor >= 0 else {
        if errno == ENOENT { return [] }
        throw AgentHTTPTransportError.transportFailed
      }
      defer { _ = close(descriptor) }
      var status = stat()
      guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
        status.st_uid == owner, status.st_gid == group,
        (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
        status.st_size > 0, status.st_size <= off_t(Self.maximumPayloadBytes + 64)
      else { throw AgentHTTPTransportError.invalidResponse }
      var bytes = Data()
      var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
      while true {
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        guard count >= 0 else { throw AgentHTTPTransportError.transportFailed }
        if count == 0 { break }
        guard bytes.count <= Self.maximumPayloadBytes + 64 - count else {
          throw AgentHTTPTransportError.invalidResponse
        }
        bytes.append(buffer, count: count)
      }
      return try Self.decode(bytes)
    }
  }

  private func persist(_ entries: [VersionLockApplicationReceiptJournalEntry]) throws {
    let retainedEntries = Self.retainedEntries(entries)
    let bytes = try Self.encode(retainedEntries)
    try withDirectory { directoryDescriptor in
      _ = unlinkat(directoryDescriptor, Self.temporaryName, 0)
      let descriptor = openat(
        directoryDescriptor, Self.temporaryName,
        O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
        S_IRUSR | S_IWUSR)
      guard descriptor >= 0 else { throw AgentHTTPTransportError.transportFailed }
      var published = false
      defer {
        _ = close(descriptor)
        if !published { _ = unlinkat(directoryDescriptor, Self.temporaryName, 0) }
      }
      guard fchown(descriptor, owner, group) == 0, fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
        throw AgentHTTPTransportError.transportFailed
      }
      try bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
          let count = Darwin.write(
            descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
          guard count > 0 else { throw AgentHTTPTransportError.transportFailed }
          offset += count
        }
      }
      guard synchronize(descriptor) == 0, lseek(descriptor, 0, SEEK_SET) == 0 else {
        throw AgentHTTPTransportError.transportFailed
      }
      guard try Self.readEntries(from: descriptor, owner: owner, group: group) == retainedEntries
      else {
        throw AgentHTTPTransportError.invalidResponse
      }
      guard synchronize(directoryDescriptor) == 0,
        renameat(directoryDescriptor, Self.temporaryName, directoryDescriptor, Self.recordName) == 0
      else { throw AgentHTTPTransportError.transportFailed }
      published = true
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

  private static func readEntries(from descriptor: Int32, owner: uid_t, group: gid_t) throws
    -> [VersionLockApplicationReceiptJournalEntry]
  {
    guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw AgentHTTPTransportError.transportFailed }
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    while true {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      guard count >= 0 else { throw AgentHTTPTransportError.transportFailed }
      if count == 0 { break }
      bytes.append(buffer, count: count)
    }
    return try decode(bytes)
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
