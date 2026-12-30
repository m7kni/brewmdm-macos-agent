import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Darwin runtime surface status journal")
struct DarwinRuntimeSurfaceStatusJournalTests {
  @Test("atomic replacement is readable and clear is compare-and-delete")
  func replaceReadAndClear() async throws {
    let fixture = try RuntimeSurfaceStatusJournalFixture()
    let first = RuntimeSurfaceStatusV1(
      state: .startupRetrying,
      reportedAtUnixMilliseconds: 10
    )
    let second = RuntimeSurfaceStatusV1(
      state: .surfacesReady,
      reportedAtUnixMilliseconds: 11
    )

    try await fixture.journal.replace(first)
    #expect(try await fixture.journal.current() == first)
    #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))
    try fixture.expectRecordMode(S_IRUSR | S_IWUSR)

    try await fixture.journal.replace(second)
    #expect(try await fixture.journal.current() == second)
    #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))

    let staleWriter = DarwinRuntimeSurfaceStatusJournal(directory: fixture.directory.path)
    #expect(try await !staleWriter.replace(first, ifCurrent: first))
    try await fixture.journal.clear(ifCurrent: first)
    #expect(try await fixture.journal.current() == second)

    try await fixture.journal.clear(ifCurrent: second)
    #expect(try await fixture.journal.current() == nil)
  }

  @Test("unsafe directory metadata is refused")
  func unsafeDirectoryIsRefused() async throws {
    let fixture = try RuntimeSurfaceStatusJournalFixture()
    guard chmod(fixture.directory.path, S_IRWXU | S_IRGRP | S_IXGRP) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    await #expect(throws: RuntimeSurfaceStatusReporterError.unavailable) {
      _ = try await fixture.journal.current()
    }
  }

  @Test("a non-regular lock is refused without changing its permissions")
  func nonRegularLockIsRefusedWithoutChangingMode() async throws {
    let fixture = try RuntimeSurfaceStatusJournalFixture()
    let lock = fixture.directory.appendingPathComponent(".runtime-surface-status.v1.lock").path
    let mode: mode_t = S_IRUSR | S_IWUSR | S_IRGRP
    try #require(mkfifo(lock, mode) == 0)
    try #require(chmod(lock, mode) == 0)

    await #expect(throws: RuntimeSurfaceStatusReporterError.unavailable) {
      _ = try await fixture.journal.current()
    }
    var status = stat()
    try #require(lstat(lock, &status) == 0)
    #expect((status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == mode,
      "Refusing a non-regular lock must not change its mode")
  }

  @Test("unsafe record metadata is refused without altering the record")
  func unsafeRecordIsRefused() async throws {
    let fixture = try RuntimeSurfaceStatusJournalFixture()
    let value = RuntimeSurfaceStatusV1(
      state: .startupRetrying,
      reportedAtUnixMilliseconds: 20
    )
    try await fixture.journal.replace(value)
    guard chmod(fixture.recordURL.path, S_IRUSR | S_IWUSR | S_IRGRP) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    await #expect(throws: RuntimeSurfaceStatusReporterError.unavailable) {
      _ = try await fixture.journal.current()
    }
    #expect(FileManager.default.fileExists(atPath: fixture.recordURL.path))
  }

  @Test("replacement reports a post-rename directory sync failure")
  func replaceDirectorySyncFailureIsReported() async throws {
    let fixture = try RuntimeSurfaceStatusJournalFixture()
    let journal = fixture.makeJournal(synchronizeDirectory: { _ in -1 })
    let value = RuntimeSurfaceStatusV1(
      state: .startupRetrying,
      reportedAtUnixMilliseconds: 30
    )

    await #expect(throws: RuntimeSurfaceStatusReporterError.unavailable) {
      try await journal.replace(value)
    }
    #expect(try await journal.current() == value)
  }

  @Test("clear reports a post-unlink directory sync failure")
  func clearDirectorySyncFailureIsReported() async throws {
    let fixture = try RuntimeSurfaceStatusJournalFixture()
    let value = RuntimeSurfaceStatusV1(
      state: .surfacesReady,
      reportedAtUnixMilliseconds: 31
    )
    try await fixture.journal.replace(value)
    let journal = fixture.makeJournal(synchronizeDirectory: { _ in -1 })

    await #expect(throws: RuntimeSurfaceStatusReporterError.unavailable) {
      try await journal.clear(ifCurrent: value)
    }
    #expect(try await journal.current() == nil)
  }
}

final class RuntimeSurfaceStatusJournalFixture {
  let directory: URL
  let journal: DarwinRuntimeSurfaceStatusJournal

  var recordURL: URL {
    directory.appendingPathComponent("runtime-surface-status.v1")
  }

  var temporaryURL: URL {
    directory.appendingPathComponent(".runtime-surface-status.v1.tmp")
  }

  init() throws {
    directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
      .appendingPathComponent("brewmdm-runtime-surface-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: false
    )
    guard chown(directory.path, geteuid(), getegid()) == 0,
      chmod(directory.path, S_IRWXU) == 0
    else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    journal = DarwinRuntimeSurfaceStatusJournal(directory: directory.path)
  }

  deinit {
    try? FileManager.default.removeItem(at: directory)
  }

  func expectRecordMode(_ expected: mode_t) throws {
    var status = stat()
    guard lstat(recordURL.path, &status) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    #expect((status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == expected)
    #expect((status.st_mode & S_IFMT) == S_IFREG)
  }

  func makeJournal(
    synchronizeDirectory: @escaping @Sendable (Int32) -> Int32
  ) -> DarwinRuntimeSurfaceStatusJournal {
    DarwinRuntimeSurfaceStatusJournal(
      directory: directory.path,
      synchronizeDirectory: synchronizeDirectory
    )
  }
}

private extension DarwinRuntimeSurfaceStatusJournal {
  func replace(_ value: RuntimeSurfaceStatusV1) throws {
    let written = try replace(value, ifCurrent: current())
    try #require(written)
  }
}
