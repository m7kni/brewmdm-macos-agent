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
  private let storage: DarwinReportingJournalStorage
  private let onLock: (@Sendable (Int32) -> Void)?
  private let synchronizeDirectory: @Sendable (Int32) -> Int32

  package init(
    directory: String = "/private/var/db/brewmdm",
    expectedOwnerID: uid_t = geteuid(),
    expectedGroupID: gid_t = getegid(),
    onLock: (@Sendable (Int32) -> Void)? = nil,
    synchronizeDirectory: @escaping @Sendable (Int32) -> Int32 = Darwin.fsync
  ) {
    storage = DarwinReportingJournalStorage(
      directory: directory, owner: expectedOwnerID, group: expectedGroupID,
      maximumRecordBytes: RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes,
      unavailable: RuntimeSurfaceStatusReporterError.unavailable,
      invalidRecord: RuntimeSurfaceStatusReporterError.unavailable,
      overLimit: RuntimeSurfaceStatusReporterError.rejected
    )
    self.onLock = onLock
    self.synchronizeDirectory = synchronizeDirectory
  }

  package func replace(_ value: RuntimeSurfaceStatusV1, ifCurrent prior: RuntimeSurfaceStatusV1?) throws -> Bool {
    let data = try encoded(value)
    return try withLock { directoryDescriptor in
      // A failed sync after rename can leave our own candidate visible.
      let current = try current(in: directoryDescriptor)
      guard current == prior || current == value else { return false }
      try storage.publish(data, as: Self.recordName, stagingAt: Self.temporaryName, in: directoryDescriptor) {
        let persisted = try RuntimeSurfaceStatusProtocolV1.decode($0)
        guard persisted == value else { throw RuntimeSurfaceStatusReporterError.unavailable }
      }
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
    guard let data = try storage.readRecord(named: Self.recordName, in: directoryDescriptor) else { return nil }
    return try RuntimeSurfaceStatusProtocolV1.decode(data)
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

  private func withLock<Result>(_ body: (Int32) throws -> Result) throws -> Result {
    try storage.withLock(named: Self.lockName, onLock: onLock, body)
  }
}
