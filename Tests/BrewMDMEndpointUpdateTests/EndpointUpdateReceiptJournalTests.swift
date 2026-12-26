import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEndpointUpdate

/// The apply-side failure every `failed` terminal outcome now carries. A
/// `failed` with no failure, or an `applied` with one, is refused by the
/// journal and by the server -- it would read as attributed when it is not.
private let applyFailureV1 = EndpointUpdateFailureV1(stage: .apply, cause: .installerFailed)

@Suite("endpoint update receipt journal")
struct EndpointUpdateReceiptJournalTests {
  @Test("Failed receipt publication releases the unpublished file and permits a retry")
  func publicationFailure() throws {
    let fixture = try ReceiptFixture()
    let store = fixture.store()
    let receipt = EndpointUpdateReceiptState.stagePending(manifestID: "00000000-0000-4000-8000-000000000001")
    try FileManager.default.createDirectory(at: fixture.recordURL, withIntermediateDirectories: false)
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) { try store.write(receipt) }
    #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))
    try FileManager.default.removeItem(at: fixture.recordURL)
    try store.write(receipt)
    #expect(try store.read() == receipt)
  }

  enum ReceiptSyncBoundary: CaseIterable, Sendable {
    case temporaryRecord, publication, clearing, staleTemporaryRemoval

    func matches(_ descriptor: Int32, recordURL: URL) -> Bool {
      var status = stat()
      guard fstat(descriptor, &status) == 0 else { return false }
      let kind = status.st_mode & S_IFMT
      switch self {
      case .temporaryRecord:
        return kind == S_IFREG
      case .publication:
        return kind == S_IFDIR && FileManager.default.fileExists(atPath: recordURL.path)
      case .clearing, .staleTemporaryRemoval:
        return kind == S_IFDIR && !FileManager.default.fileExists(atPath: recordURL.path)
      }
    }
  }

  @Test("receipt transitions survive interrupted file and directory syncs", arguments: ReceiptSyncBoundary.allCases)
  func receiptStoreRetriesInterruptedSync(_ boundary: ReceiptSyncBoundary) throws {
    let fixture = try ReceiptFixture()
    let state = EndpointUpdateReceiptState.stagePending(manifestID: "00000000-0000-4000-8000-000000000001")
    let recordURL = fixture.recordURL
    let calls = Mutex(0)
    let store = fixture.store(syscalls: .init(fsync: { descriptor in
      if boundary.matches(descriptor, recordURL: recordURL) {
        let attempt = calls.withLock { count in
          count += 1
          return count
        }
        if attempt <= 2 {
          errno = EINTR
          return -1
        }
      }
      return Darwin.fsync(descriptor)
    }))

    if boundary == .clearing {
      try fixture.store().write(state)
    } else if boundary == .staleTemporaryRemoval {
      try fixture.writeTemporaryRecord(Data("crash-left".utf8))
    }
    let successor: EndpointUpdateReceiptState? = boundary == .clearing ? nil : state
    let changed = try store.compareAndSet(expected: boundary == .clearing ? state : nil, successor: successor)
    try #require(changed)
    #expect(try fixture.store().read() == successor)
    #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))
    #expect(calls.withLock { $0 } == 3)
  }

  @Test("a permanent file sync error does not publish a replacement receipt")
  func receiptStoreDoesNotRetryPermanentSyncFailure() throws {
    let fixture = try ReceiptFixture()
    let prior = EndpointUpdateReceiptState.stagePending(manifestID: "00000000-0000-4000-8000-000000000001")
    let successor = EndpointUpdateReceiptState.staged(manifestID: "00000000-0000-4000-8000-000000000001")
    try fixture.store().write(prior)
    let calls = Mutex(0)
    let store = fixture.store(syscalls: .init(fsync: { descriptor in
      let first = calls.withLock { count in
        count += 1
        return count == 1
      }
      if first {
        errno = EIO
        return -1
      }
      return Darwin.fsync(descriptor)
    }))

    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try store.compareAndSet(expected: prior, successor: successor)
    }
    #expect(try fixture.store().read() == prior)
    #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))
    #expect(calls.withLock { $0 } == 1)
  }

  @Test("manifest identifiers use the durable canonical UUID rule")
  func canonicalManifestIdentifiers() {
    #expect(EndpointUpdateManifestID.isCanonical("00000000-0000-4000-8000-000000000001"))
    #expect(!EndpointUpdateManifestID.isCanonical("00000000-0000-4000-8000-00000000000A"))
    #expect(!EndpointUpdateManifestID.isCanonical("not-a-uuid"))
  }

  @Test("stage receipt is durable before delivery and survives restart")
  func stageReceiptSurvivesRestart() async throws {
    let store = InMemoryEndpointUpdateReceiptStore()
    let transport = ReceiptTransport()
    let journal = EndpointUpdateReceiptJournal(
      store: store,
      client: EndpointUpdateDeliveryClient(transport: transport)
    )

    try await journal.enqueueStage(manifestID: "00000000-0000-4000-8000-000000000001")
    #expect(await transport.requestCount() == 0)

    let restarted = EndpointUpdateReceiptJournal(
      store: store,
      client: EndpointUpdateDeliveryClient(transport: ReceiptTransport())
    )
    #expect(try await restarted.current() == .stagePending(
      manifestID: "00000000-0000-4000-8000-000000000001"
    ))
  }

  @Test("a late terminal answer cannot clean up a newer staged package")
  func lateAnswerPreservesNewStage() async throws {
    let fixture = try ReceiptFixture()
    try await checkLateAnswer(fixture.store())
    try await checkLateAnswer(InMemoryEndpointUpdateReceiptStore())
  }

  private func checkLateAnswer(_ store: some EndpointUpdateReceiptStoring) async throws {
    let old = "00000000-0000-4000-8000-000000000001"
    let next = "00000000-0000-4000-8000-000000000002"
    let cleanup = ReceiptCleanup()
    let other = EndpointUpdateReceiptJournal(
      store: store, client: EndpointUpdateDeliveryClient(transport: ReceiptTransport()),
      terminalCleanup: { try cleanup.run() }
    )
    try store.write(.terminalPending(manifestID: old, outcome: .applied, failure: nil))
    let transport = ReceiptTransport(beforeReply: {
      try await other.drain()
      try await other.enqueueStage(manifestID: next)
      try await other.drain()
    })
    let late = EndpointUpdateReceiptJournal(
      store: store, client: EndpointUpdateDeliveryClient(transport: transport),
      terminalCleanup: { try cleanup.run() }
    )

    await #expect(throws: EndpointUpdateReceiptJournalError.conflict) { try await late.drain() }
    #expect(try store.read() == .staged(manifestID: next))
    #expect(cleanup.calls == 1)
  }

  @Test("each receipt phase survives a Darwin-store restart")
  func eachPhaseSurvivesDarwinStoreRestart() async throws {
    let fixture = try ReceiptFixture()
    let manifestID = "00000000-0000-4000-8000-000000000001"
    let transport = ReceiptTransport()
    let first = fixture.journal(transport: transport)

    try await first.enqueueStage(manifestID: manifestID)
    #expect(try await fixture.journal(transport: transport).current() == .stagePending(manifestID: manifestID))

    try await first.drain()
    #expect(try await fixture.journal(transport: transport).current() == .staged(manifestID: manifestID))

    try await fixture.journal(transport: transport).enqueueTerminal(manifestID: manifestID, outcome: .applied, failure: nil)
    #expect(try await fixture.journal(transport: transport).current() == .terminalPending(
      manifestID: manifestID,
      outcome: .applied,
      failure: nil
    ))

    try await fixture.journal(transport: transport).drain()
    #expect(try await fixture.journal(transport: transport).current() == nil)
  }

  @Test("exact receipt replays are idempotent and conflicting identities fail closed")
  func replaysAreIdempotentAndConflictsFailClosed() async throws {
    let manifestID = "00000000-0000-4000-8000-000000000001"
    let otherManifestID = "00000000-0000-4000-8000-000000000002"
    let journal = EndpointUpdateReceiptJournal(
      store: InMemoryEndpointUpdateReceiptStore(),
      client: EndpointUpdateDeliveryClient(transport: ReceiptTransport())
    )

    try await journal.enqueueStage(manifestID: manifestID)
    try await journal.enqueueStage(manifestID: manifestID)
    await #expect(throws: EndpointUpdateReceiptJournalError.conflict) {
      try await journal.enqueueStage(manifestID: otherManifestID)
    }
    await #expect(throws: EndpointUpdateReceiptJournalError.conflict) {
      try await journal.enqueueTerminal(manifestID: manifestID, outcome: .applied, failure: nil)
    }

    try await journal.drain()
    try await journal.enqueueStage(manifestID: manifestID)
    try await journal.enqueueTerminal(manifestID: manifestID, outcome: .applied, failure: nil)
    try await journal.enqueueTerminal(manifestID: manifestID, outcome: .applied, failure: nil)
    await #expect(throws: EndpointUpdateReceiptJournalError.conflict) {
      try await journal.enqueueTerminal(manifestID: manifestID, outcome: .failed, failure: applyFailureV1)
    }
    await #expect(throws: EndpointUpdateReceiptJournalError.conflict) {
      try await journal.enqueueTerminal(manifestID: otherManifestID, outcome: .applied, failure: nil)
    }
  }

  @Test("delivery failure retains exact state until a later successful receipt")
  func deliveryFailureRetainsThenSuccessClears() async throws {
    let manifestID = "00000000-0000-4000-8000-000000000001"
    let store = InMemoryEndpointUpdateReceiptStore()
    let transport = ReceiptTransport(outcomes: [.failure, .success, .failure, .success])
    let journal = EndpointUpdateReceiptJournal(
      store: store,
      client: EndpointUpdateDeliveryClient(transport: transport)
    )

    try await journal.enqueueStage(manifestID: manifestID)
    await #expect(throws: EndpointUpdateDeliveryError.transportFailed) { try await journal.drain() }
    #expect(try await journal.current() == .stagePending(manifestID: manifestID))
    try await journal.drain()
    #expect(try await journal.current() == .staged(manifestID: manifestID))

    try await journal.enqueueTerminal(manifestID: manifestID, outcome: .failed, failure: applyFailureV1)
    await #expect(throws: EndpointUpdateDeliveryError.transportFailed) { try await journal.drain() }
    #expect(try await journal.current() == .terminalPending(manifestID: manifestID, outcome: .failed, failure: applyFailureV1))
    try await journal.drain()
    #expect(try await journal.current() == nil)
  }

  @Test("terminal cleanup succeeds before the journal becomes empty")
  func terminalCleanupPrecedesClear() async throws {
    let manifestID = "00000000-0000-4000-8000-000000000001"
    let store = InMemoryEndpointUpdateReceiptStore()
    let cleanup = ReceiptCleanup()
    let journal = EndpointUpdateReceiptJournal(
      store: store,
      client: EndpointUpdateDeliveryClient(transport: ReceiptTransport()),
      terminalCleanup: { try cleanup.run() }
    )
    try await journal.enqueueStage(manifestID: manifestID)
    try await journal.drain()
    try await journal.enqueueTerminal(manifestID: manifestID, outcome: .applied, failure: nil)

    cleanup.fail = true
    await #expect(throws: ReceiptCleanup.Error.refused) { try await journal.drain() }
    #expect(try await journal.current() == .terminalPending(
      manifestID: manifestID,
      outcome: .applied,
      failure: nil
    ))

    cleanup.fail = false
    try await journal.drain()
    #expect(cleanup.calls == 2)
    #expect(try await journal.current() == nil)
  }

  @Test("unsafe, corrupt, and oversized Darwin records fail closed")
  func DarwinStoreRejectsUnsafeAndCorruptRecords() throws {
    let fixture = try ReceiptFixture()
    try fixture.writeRecord(Data("not-json".utf8))
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) { try fixture.store().read() }

    try fixture.writeRecord(Data("{\"phase\":\"staged\",\"manifestId\":\"00000000-0000-4000-8000-000000000001\",\"unexpected\":true}".utf8))
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) { try fixture.store().read() }

    try fixture.writeRecord(Data("{\"manifestId\":\"00000000-0000-4000-8000-000000000001\",\"manifestId\":\"00000000-0000-4000-8000-000000000001\",\"phase\":\"staged\"}".utf8))
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) { try fixture.store().read() }

    try fixture.writeRecord(Data(repeating: 0x20, count: EndpointUpdateLimitsV1.outerIngressBytes + 1))
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) { try fixture.store().read() }

    try fixture.writeRecord(Data("{\"phase\":\"staged\",\"manifestId\":\"00000000-0000-4000-8000-000000000001\"}".utf8))
    let replacement = fixture.directory.appending(path: "replacement")
    try Data("replacement".utf8).write(to: replacement)
    try FileManager.default.removeItem(at: fixture.recordURL)
    try FileManager.default.createSymbolicLink(at: fixture.recordURL, withDestinationURL: replacement)
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) { try fixture.store().read() }
  }

  @Test("a hard-linked durable record fails closed without mutation")
  func DarwinStoreRejectsHardLinkedDurableRecordWithoutMutation() throws {
    let fixture = try ReceiptFixture()
    let store = fixture.store()
    let staged = EndpointUpdateReceiptState.staged(
      manifestID: "00000000-0000-4000-8000-000000000001"
    )
    try store.write(staged)
    guard link(fixture.recordURL.path, fixture.recordAliasURL.path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let original = try Data(contentsOf: fixture.recordURL)
    var originalStatus = stat()
    #expect(lstat(fixture.recordURL.path, &originalStatus) == 0)
    #expect(originalStatus.st_nlink == 2)

    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try store.read()
    }
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try store.compareAndSet(
        expected: staged,
        successor: .terminalPending(
          manifestID: "00000000-0000-4000-8000-000000000001",
          outcome: .applied,
          failure: nil
        )
      )
    }

    var recordStatus = stat()
    var aliasStatus = stat()
    #expect(lstat(fixture.recordURL.path, &recordStatus) == 0)
    #expect(lstat(fixture.recordAliasURL.path, &aliasStatus) == 0)
    #expect(recordStatus.st_ino == originalStatus.st_ino)
    #expect(aliasStatus.st_ino == originalStatus.st_ino)
    #expect(recordStatus.st_nlink == 2)
    #expect(aliasStatus.st_nlink == 2)
    let modeMask = mode_t(S_IFMT | S_IRWXU | S_IRWXG | S_IRWXO)
    #expect((recordStatus.st_mode & modeMask) == (originalStatus.st_mode & modeMask))
    #expect((aliasStatus.st_mode & modeMask) == (originalStatus.st_mode & modeMask))
    #expect(recordStatus.st_uid == originalStatus.st_uid)
    #expect(aliasStatus.st_uid == originalStatus.st_uid)
    #expect(recordStatus.st_gid == originalStatus.st_gid)
    #expect(aliasStatus.st_gid == originalStatus.st_gid)
    #expect(recordStatus.st_size == originalStatus.st_size)
    #expect(aliasStatus.st_size == originalStatus.st_size)
    #expect(try Data(contentsOf: fixture.recordURL) == original)
    #expect(try Data(contentsOf: fixture.recordAliasURL) == original)
  }

  @Test("a safe crash-left temporary record is recovered before publication")
  func DarwinStoreRecoversSafeTemporaryRecord() throws {
    let fixture = try ReceiptFixture()
    let state = EndpointUpdateReceiptState.stagePending(
      manifestID: "00000000-0000-4000-8000-000000000001"
    )
    try fixture.writeTemporaryRecord(Data("crash-left".utf8))

    try fixture.store().write(state)

    #expect(try fixture.store().read() == state)
    #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))
  }

  @Test("a substituted temporary record fails closed")
  func DarwinStoreRejectsSubstitutedTemporaryRecord() throws {
    let fixture = try ReceiptFixture()
    let replacement = fixture.directory.appending(path: "replacement")
    try Data("replacement".utf8).write(to: replacement)
    try FileManager.default.createSymbolicLink(
      at: fixture.temporaryURL,
      withDestinationURL: replacement
    )

    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try fixture.store().write(.stagePending(
        manifestID: "00000000-0000-4000-8000-000000000001"
      ))
    }
    #expect(try Data(contentsOf: replacement) == Data("replacement".utf8))
  }

  @Test("group-writable journal directories and malformed lock records fail closed")
  func DarwinStoreRejectsUnsafeDirectoryAndLock() throws {
    let unsafeDirectory = try ReceiptFixture()
    try unsafeDirectory.setDirectoryMode(S_IRWXU | S_IWGRP | S_IXGRP)
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try unsafeDirectory.store().read()
    }

    let worldWritableDirectory = try ReceiptFixture()
    try worldWritableDirectory.setDirectoryMode(S_IRWXU | S_IWOTH | S_IXOTH)
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try worldWritableDirectory.store().read()
    }

    let unsafeLock = try ReceiptFixture()
    try unsafeLock.writeLock(mode: S_IRUSR | S_IWUSR | S_IWGRP)
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try unsafeLock.store().read()
    }

    let linkedLock = try ReceiptFixture()
    try linkedLock.writeLock(mode: S_IRUSR | S_IWUSR)
    guard link(linkedLock.lockURL.path, linkedLock.lockAliasURL.path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try linkedLock.store().read()
    }
  }

  @Test("stores reject malformed states at write and compare-and-set boundaries")
  func storesRejectMalformedStatesAtMutationBoundaries() throws {
    let fixture = try ReceiptFixture()
    let malformed = EndpointUpdateReceiptState.stagePending(manifestID: "not-a-manifest-id")

    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try fixture.store().write(malformed)
    }
    #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
      try fixture.store().compareAndSet(expected: malformed, successor: nil)
    }
  }

  @Test("concurrent enqueue attempts are serialized to one durable receipt")
  func concurrentEnqueuesAreSerialized() async throws {
    let store = InMemoryEndpointUpdateReceiptStore()
    let journal = EndpointUpdateReceiptJournal(
      store: store,
      client: EndpointUpdateDeliveryClient(transport: ReceiptTransport())
    )
    let firstID = "00000000-0000-4000-8000-000000000001"
    let secondID = "00000000-0000-4000-8000-000000000002"

    let outcomes = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
      group.addTask {
        do { try await journal.enqueueStage(manifestID: firstID); return true }
        catch { return false }
      }
      group.addTask {
        do { try await journal.enqueueStage(manifestID: secondID); return true }
        catch { return false }
      }
      var results = [Bool]()
      for await result in group { results.append(result) }
      return results
    }
    #expect(outcomes.filter { $0 }.count == 1)
    let current = try await journal.current()
    #expect(current == .stagePending(manifestID: firstID)
      || current == .stagePending(manifestID: secondID))
  }

  @Test("separate journals cannot both claim an empty receipt slot")
  func separateJournalsCannotBothClaimAnEmptyReceiptSlot() async throws {
    let store = InMemoryEndpointUpdateReceiptStore()
    let firstID = "00000000-0000-4000-8000-000000000001"
    let secondID = "00000000-0000-4000-8000-000000000002"
    let first = EndpointUpdateReceiptJournal(
      store: store,
      client: EndpointUpdateDeliveryClient(transport: ReceiptTransport())
    )
    let second = EndpointUpdateReceiptJournal(
      store: store,
      client: EndpointUpdateDeliveryClient(transport: ReceiptTransport())
    )

    let outcomes = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
      group.addTask {
        do { try await first.enqueueStage(manifestID: firstID); return true }
        catch { return false }
      }
      group.addTask {
        do { try await second.enqueueStage(manifestID: secondID); return true }
        catch { return false }
      }
      var results = [Bool]()
      for await result in group { results.append(result) }
      return results
    }

    #expect(outcomes.filter { $0 }.count == 1)
  }

  @Test("separate Darwin stores cannot both claim an empty receipt slot")
  func separateDarwinStoresCannotBothClaimAnEmptyReceiptSlot() async throws {
    let fixture = try ReceiptFixture()
    let firstID = "00000000-0000-4000-8000-000000000001"
    let secondID = "00000000-0000-4000-8000-000000000002"
    let first = fixture.journal(transport: ReceiptTransport())
    let second = fixture.journal(transport: ReceiptTransport())

    let outcomes = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
      group.addTask {
        do { try await first.enqueueStage(manifestID: firstID); return true }
        catch { return false }
      }
      group.addTask {
        do { try await second.enqueueStage(manifestID: secondID); return true }
        catch { return false }
      }
      var results = [Bool]()
      for await result in group { results.append(result) }
      return results
    }

    #expect(outcomes.filter { $0 }.count == 1)
    let current = try fixture.store().read()
    #expect(current == .stagePending(manifestID: firstID)
      || current == .stagePending(manifestID: secondID))
  }
}

private final class ReceiptCleanup: @unchecked Sendable {
  enum Error: Swift.Error { case refused }
  private let lock = NSLock()
  private var shouldFail = false
  private var count = 0

  var fail: Bool {
    get { lock.withLock { shouldFail } }
    set { lock.withLock { shouldFail = newValue } }
  }

  var calls: Int { lock.withLock { count } }

  func run() throws {
    try lock.withLock {
      count += 1
      if shouldFail { throw Error.refused }
    }
  }
}

private enum ReceiptTransportOutcome: Sendable {
  case success
  case failure
}

private enum ReceiptTransportError: Error {
  case unavailable
}

private actor ReceiptTransport: EndpointUpdateHTTPTransport {
  private var outcomes: [ReceiptTransportOutcome]
  private var requests = 0

  private let beforeReply: @Sendable () async throws -> Void

  init(outcomes: [ReceiptTransportOutcome] = [], beforeReply: @escaping @Sendable () async throws -> Void = {}) {
    self.beforeReply = beforeReply
    self.outcomes = outcomes
  }

  func send(_ request: EndpointUpdateHTTPRequest) async throws -> EndpointUpdateHTTPResponse {
    requests += 1
    try await beforeReply()
    let outcome = outcomes.isEmpty ? .success : outcomes.removeFirst()
    guard outcome == .success else { throw ReceiptTransportError.unavailable }
    return EndpointUpdateHTTPResponse(
      statusCode: 204,
      contentType: nil,
      contentEncoding: nil,
      cacheControl: "no-store",
      body: Data()
    )
  }

  func requestCount() -> Int { requests }
}

private final class ReceiptFixture: @unchecked Sendable {
  let directory: URL
  var recordURL: URL { directory.appending(path: "endpoint-update-receipt-v1.json") }
  var recordAliasURL: URL { directory.appending(path: "endpoint-update-receipt-v1.json.alias") }
  var temporaryURL: URL { directory.appending(path: ".endpoint-update-receipt-v1.json.tmp") }
  var lockURL: URL { directory.appending(path: ".endpoint-update-receipt-v1.lock") }
  var lockAliasURL: URL { directory.appending(path: ".endpoint-update-receipt-v1.lock.alias") }

  init() throws {
    directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
      .appending(path: "brewmdm-receipt-journal-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    guard chown(directory.path, geteuid(), getegid()) == 0,
          chmod(directory.path, S_IRWXU) == 0
    else { throw POSIXError(.EPERM) }
  }

  deinit { try? FileManager.default.removeItem(at: directory) }

  func store(syscalls: EndpointUpdatePOSIXSyscalls = .live) -> DarwinEndpointUpdateReceiptStore {
    DarwinEndpointUpdateReceiptStore(
      testDirectory: directory.path,
      expectedOwnerID: geteuid(),
      expectedGroupID: getegid(),
      syscalls: syscalls
    )
  }

  func journal(transport: ReceiptTransport) -> EndpointUpdateReceiptJournal<DarwinEndpointUpdateReceiptStore> {
    EndpointUpdateReceiptJournal(
      store: store(),
      client: EndpointUpdateDeliveryClient(transport: transport)
    )
  }

  func writeRecord(_ data: Data) throws {
    try? FileManager.default.removeItem(at: recordURL)
    try data.write(to: recordURL)
    guard chown(recordURL.path, geteuid(), getegid()) == 0,
          chmod(recordURL.path, S_IRUSR | S_IWUSR) == 0
    else { throw POSIXError(.EPERM) }
  }

  func writeTemporaryRecord(_ data: Data) throws {
    try data.write(to: temporaryURL)
    guard chown(temporaryURL.path, geteuid(), getegid()) == 0,
          chmod(temporaryURL.path, S_IRUSR | S_IWUSR) == 0
    else { throw POSIXError(.EPERM) }
  }

  func writeLock(mode: mode_t) throws {
    try Data().write(to: lockURL)
    guard chown(lockURL.path, geteuid(), getegid()) == 0,
          chmod(lockURL.path, mode) == 0
    else { throw POSIXError(.EPERM) }
  }

  func setDirectoryMode(_ mode: mode_t) throws {
    guard chmod(directory.path, mode) == 0 else { throw POSIXError(.EPERM) }
  }
}
