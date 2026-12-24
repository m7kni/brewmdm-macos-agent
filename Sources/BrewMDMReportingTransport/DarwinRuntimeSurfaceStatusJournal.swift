import BrewMDMProtocol
import Darwin
import Foundation

/// A descriptor-relative, one-record journal. The record is persisted before
/// transport; an interrupted write can leave at most an ignored temp file.
package actor DarwinRuntimeSurfaceStatusJournal: RuntimeSurfaceStatusJournal {
  package static let shared = DarwinRuntimeSurfaceStatusJournal()
  private static let recordName = "runtime-surface-status.v1"
  private static let temporaryName = ".runtime-surface-status.v1.tmp"
  private static let lockName = ".runtime-surface-status.v1.lock"
  private let directory: String
  private let onLock: (@Sendable (Int32) -> Void)?
  private let expectedOwnerID: uid_t
  private let expectedGroupID: gid_t
  private let synchronizeDirectory: @Sendable (Int32) -> Int32

  package init(
    directory: String = "/private/var/db/brewmdm",
    expectedOwnerID: uid_t = geteuid(),
    expectedGroupID: gid_t = getegid(),
    onLock: (@Sendable (Int32) -> Void)? = nil,
    synchronizeDirectory: @escaping @Sendable (Int32) -> Int32 = Darwin.fsync
  ) {
    self.directory = directory
    self.expectedOwnerID = expectedOwnerID
    self.expectedGroupID = expectedGroupID
    self.onLock = onLock
    self.synchronizeDirectory = synchronizeDirectory
  }

  package func replace(_ value: RuntimeSurfaceStatusV1, ifCurrent prior: RuntimeSurfaceStatusV1?) throws -> Bool {
    let data = try encoded(value)
    return try withLock { directoryDescriptor in
      // A failed sync after rename can leave our own candidate visible.
      let current = try current(in: directoryDescriptor)
      guard current == prior || current == value else { return false }
      _ = unlinkat(directoryDescriptor, Self.temporaryName, 0)
      let descriptor = openat(
        directoryDescriptor,
        Self.temporaryName,
        O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
        S_IRUSR | S_IWUSR
      )
      guard descriptor >= 0 else { throw RuntimeSurfaceStatusReporterError.unavailable }
      var published = false
      defer {
        _ = close(descriptor)
        if !published { _ = unlinkat(directoryDescriptor, Self.temporaryName, 0) }
      }
      guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
        fchmod(descriptor, S_IRUSR | S_IWUSR) == 0
      else { throw RuntimeSurfaceStatusReporterError.unavailable }
      try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
          let count = Darwin.write(
            descriptor,
            bytes.baseAddress!.advanced(by: offset),
            bytes.count - offset
          )
          guard count > 0 else { throw RuntimeSurfaceStatusReporterError.unavailable }
          offset += count
        }
      }
      guard fsync(descriptor) == 0,
        lseek(descriptor, 0, SEEK_SET) == 0,
        try read(from: descriptor) == value,
        fsync(directoryDescriptor) == 0,
        renameat(
          directoryDescriptor,
          Self.temporaryName,
          directoryDescriptor,
          Self.recordName
        ) == 0
      else { throw RuntimeSurfaceStatusReporterError.unavailable }
      published = true
      guard synchronizeDirectory(directoryDescriptor) == 0 else {
        throw RuntimeSurfaceStatusReporterError.unavailable
      }
      return true
    }
  }

  package func current() throws -> RuntimeSurfaceStatusV1? {
    try withLock { try current(in: $0) }
  }

  private func current(in directoryDescriptor: Int32) throws -> RuntimeSurfaceStatusV1? {
    let descriptor = openat(
      directoryDescriptor,
      Self.recordName,
      O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
    )
    guard descriptor >= 0 else {
      if errno == ENOENT { return nil }
      throw RuntimeSurfaceStatusReporterError.unavailable
    }
    defer { _ = close(descriptor) }
    return try read(from: descriptor)
  }

  package func clear(ifCurrent value: RuntimeSurfaceStatusV1) throws {
    try withLock { directoryDescriptor in
      guard try current(in: directoryDescriptor) == value else { return }
      guard unlinkat(directoryDescriptor, Self.recordName, 0) == 0 else {
        throw RuntimeSurfaceStatusReporterError.unavailable
      }
      guard synchronizeDirectory(directoryDescriptor) == 0 else {
        throw RuntimeSurfaceStatusReporterError.unavailable
      }
    }
  }

  private func encoded(_ value: RuntimeSurfaceStatusV1) throws -> Data {
    let data = try JSONEncoder().encode(value)
    guard data.count <= RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes,
      try RuntimeSurfaceStatusProtocolV1.decode(data) == value
    else { throw RuntimeSurfaceStatusReporterError.rejected }
    return data
  }
  private func read(from descriptor: Int32) throws -> RuntimeSurfaceStatusV1 {
    var status = stat()
    guard fstat(descriptor, &status) == 0,
      (status.st_mode & S_IFMT) == S_IFREG,
      status.st_uid == expectedOwnerID,
      status.st_gid == expectedGroupID,
      (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
      status.st_size > 0,
      status.st_size <= RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes
    else { throw RuntimeSurfaceStatusReporterError.unavailable }
    var data = Data()
    var buffer = [UInt8](
      repeating: 0,
      count: RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes
    )
    while true {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      guard count >= 0 else { throw RuntimeSurfaceStatusReporterError.unavailable }
      if count == 0 { break }
      guard data.count <= RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes - count else {
        throw RuntimeSurfaceStatusReporterError.rejected
      }
      data.append(buffer, count: count)
    }
    return try RuntimeSurfaceStatusProtocolV1.decode(data)
  }
  private func withLock<Result>(_ body: (Int32) throws -> Result) throws -> Result {
    let directoryDescriptor = open(
      directory,
      O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
    )
    guard directoryDescriptor >= 0 else { throw RuntimeSurfaceStatusReporterError.unavailable }
    defer { _ = close(directoryDescriptor) }
    var status = stat()
    guard fstat(directoryDescriptor, &status) == 0,
      (status.st_mode & S_IFMT) == S_IFDIR,
      status.st_uid == expectedOwnerID,
      status.st_gid == expectedGroupID,
      (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
    else { throw RuntimeSurfaceStatusReporterError.unavailable }
    let lock = openat(
      directoryDescriptor,
      Self.lockName,
      O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
      S_IRUSR | S_IWUSR
    )
    guard lock >= 0 else { throw RuntimeSurfaceStatusReporterError.unavailable }
    defer { _ = close(lock) }
    guard fchown(lock, expectedOwnerID, expectedGroupID) == 0,
      fchmod(lock, S_IRUSR | S_IWUSR) == 0,
      flock(lock, LOCK_EX) == 0
    else { throw RuntimeSurfaceStatusReporterError.unavailable }
    defer { _ = flock(lock, LOCK_UN) }
    onLock?(lock)
    return try body(directoryDescriptor)
  }
}
