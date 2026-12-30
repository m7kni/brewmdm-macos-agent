import Darwin
import Foundation

/// Descriptor-relative I/O for reporting journals. Each journal owns its names,
/// record validation and handling of errors after a record becomes visible.
struct DarwinReportingJournalStorage: Sendable {
  private static let permissionsMask: mode_t = S_IRWXU | S_IRWXG | S_IRWXO
  private static let recordMode: mode_t = S_IRUSR | S_IWUSR

  let directory: String
  let owner: uid_t
  let group: gid_t
  let maximumRecordBytes: Int
  let unavailable: any Error
  let invalidRecord: any Error
  let overLimit: any Error

  func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
    let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard descriptor >= 0 else { throw unavailable }
    defer { _ = close(descriptor) }
    var status = stat()
    guard fstat(descriptor, &status) == 0,
      matches(status, type: S_IFDIR, mode: S_IRWXU)
    else { throw unavailable }
    return try body(descriptor)
  }

  func withLock<Result>(
    named name: String, onLock: (@Sendable (Int32) -> Void)?, _ body: (Int32) throws -> Result
  ) throws -> Result {
    try withDirectory { directoryDescriptor in
      let descriptor = openat(
        directoryDescriptor, name,
        O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH, Self.recordMode
      )
      guard descriptor >= 0 else { throw unavailable }
      defer { _ = close(descriptor) }
      var status = stat()
      // Check the kind before normalising ownership and permissions.
      guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
        setPrivateMetadata(on: descriptor),
        fstat(descriptor, &status) == 0, matches(status, type: S_IFREG, mode: Self.recordMode),
        flock(descriptor, LOCK_EX) == 0
      else { throw unavailable }
      defer { _ = flock(descriptor, LOCK_UN) }
      onLock?(descriptor)
      return try body(directoryDescriptor)
    }
  }

  func readRecord(named name: String, in directoryDescriptor: Int32) throws -> Data? {
    let descriptor = openat(
      directoryDescriptor, name,
      O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
    )
    guard descriptor >= 0 else {
      if errno == ENOENT { return nil }
      throw unavailable
    }
    defer { _ = close(descriptor) }
    return try read(from: descriptor)
  }

  private func read(from descriptor: Int32) throws -> Data {
    var status = stat()
    guard fstat(descriptor, &status) == 0, matches(status, type: S_IFREG, mode: Self.recordMode),
      status.st_size > 0, status.st_size <= off_t(maximumRecordBytes)
    else { throw invalidRecord }

    var data = Data()
    var buffer = [UInt8](repeating: 0, count: min(maximumRecordBytes, 64 * 1_024))
    while true {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      guard count >= 0 else { throw unavailable }
      if count == 0 { return data }
      guard data.count <= maximumRecordBytes - count else { throw overLimit }
      data.append(buffer, count: count)
    }
  }

  /// Returns after rename. The caller owns the post-rename directory sync.
  func publish(
    _ data: Data, as recordName: String, stagingAt temporaryName: String, in directoryDescriptor: Int32,
    synchronize: (Int32) -> Int32 = Darwin.fsync, verify: (Data) throws -> Void
  ) throws {
    _ = unlinkat(directoryDescriptor, temporaryName, 0)
    let descriptor = openat(
      directoryDescriptor, temporaryName,
      O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH, Self.recordMode
    )
    guard descriptor >= 0 else { throw unavailable }
    var published = false
    defer {
      _ = close(descriptor)
      if !published { _ = unlinkat(directoryDescriptor, temporaryName, 0) }
    }
    guard setPrivateMetadata(on: descriptor) else { throw unavailable }
    try data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        guard count > 0 else { throw unavailable }
        offset += count
      }
    }
    guard synchronize(descriptor) == 0, lseek(descriptor, 0, SEEK_SET) == 0 else { throw unavailable }
    try verify(read(from: descriptor))
    guard synchronize(directoryDescriptor) == 0,
      renameat(directoryDescriptor, temporaryName, directoryDescriptor, recordName) == 0
    else { throw unavailable }
    published = true
  }

  private func matches(_ status: stat, type: mode_t, mode: mode_t) -> Bool {
    (status.st_mode & S_IFMT) == type && status.st_uid == owner && status.st_gid == group
      && (status.st_mode & Self.permissionsMask) == mode
  }

  private func setPrivateMetadata(on descriptor: Int32) -> Bool {
    fchown(descriptor, owner, group) == 0 && fchmod(descriptor, Self.recordMode) == 0
  }
}
