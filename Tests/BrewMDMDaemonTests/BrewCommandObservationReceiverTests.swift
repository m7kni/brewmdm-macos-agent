import BrewMDMReportingTransport
import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("brew command observation receiver")
struct BrewCommandObservationReceiverTests {
  @Test("drains exact bounded records without overlapping buffer access")
  func drainsExactRecords() throws {
    let receiver = BrewCommandObservationReceiver(
      receive: { buffer in
        buffer.baseAddress!.storeBytes(of: 1, as: UInt8.self)
        buffer.baseAddress!.advanced(by: 1).storeBytes(of: 0, as: UInt8.self)
        buffer.baseAddress!.advanced(by: 2).storeBytes(of: 0, as: UInt8.self)
        return 3
      }
    )
    #expect(receiver.drain() == [.init(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    )])
  }

  @Test("bounds flood input and never returns malformed source bytes")
  func boundsFloodInput() {
    let datagrams = DatagramSequence([
      [1, 0], [1, 255, 0], [1, 0, 0], [1, 0, 0], [1, 0, 0],
    ])
    let receiver = BrewCommandObservationReceiver(receive: { buffer in
      datagrams.receive(into: buffer)
    })

    let observations = receiver.drain(maximumDatagrams: 3)

    #expect(observations == [.init(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    )])
    #expect(datagrams.remaining == 2)
  }

  @Test("stops draining when the nonblocking socket is empty")
  func stopsAtEmptySocket() {
    var receiveCalls = 0
    let receiver = BrewCommandObservationReceiver(receive: { _ in
      receiveCalls += 1
      return -1
    })

    #expect(receiver.drain(maximumDatagrams: 64).isEmpty)
    #expect(receiveCalls == 1)
  }

  @Test("rejects an oversized kernel datagram instead of accepting its prefix")
  func rejectsKernelTruncation() throws {
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString).path
    let socket = try BrewCommandObservationSocket(path: path)
    defer { socket.close() }
    let sender = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
    guard sender >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(sender) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let copied = withUnsafeMutableBytes(of: &address.sun_path) { destination in
      path.withCString { source in
        strlcpy(
          destination.baseAddress!.assumingMemoryBound(to: CChar.self),
          source,
          destination.count
        )
      }
    }
    #expect(copied < MemoryLayout.size(ofValue: address.sun_path))
    let bytes: [UInt8] = [1, 0, 0, 99]
    let sent = bytes.withUnsafeBytes { payload in
      withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.sendto(
            sender,
            payload.baseAddress,
            payload.count,
            0,
            $0,
            socklen_t(MemoryLayout<sockaddr_un>.size)
          )
        }
      }
    }
    #expect(sent == bytes.count)

    #expect(socket.makeReceiver().drain().isEmpty)
  }

  @Test("fixed socket allows unprivileged observation without directory mutation")
  func fixedSocketAllowsUnprivilegedObservation() throws {
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString).path
    let socket = try BrewCommandObservationSocket(path: path)
    defer { socket.close() }
    var metadata = stat()
    #expect(lstat(path, &metadata) == 0)
    #expect(metadata.st_mode & 0o777 == 0o666)
  }

  @Test("retained runtime records independently of offers and closes on cancellation")
  func runtimeRecordsAndClosesOnCancellation() async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let recorder = BrewCommandTelemetryRecorder.userOrigin(directory: directory)
    let state = RuntimeState()
    let receiver = BrewCommandObservationReceiver(receive: { buffer in
      guard state.takeObservation() else { return -1 }
      buffer.baseAddress!.storeBytes(of: 1, as: UInt8.self)
      buffer.baseAddress!.advanced(by: 1).storeBytes(of: 0, as: UInt8.self)
      buffer.baseAddress!.advanced(by: 2).storeBytes(of: 0, as: UInt8.self)
      return 3
    }, close: {
      state.markClosed()
    })
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { receiver },
      recorder: recorder,
      status: .available,
      report: { status in
        state.record(status: status)
        return nil
      },
      sleep: { duration in
        state.record(sleep: duration)
        try await Task.sleep(for: .milliseconds(2))
      }
    )

    let task = Task { await runtime.run() }
    for _ in 0..<200 where recorder.snapshot().counters.isEmpty { await Task.yield() }
    task.cancel()
    await task.value

    #expect(recorder.snapshot().counters.first?.invocationCount == 1)
    #expect(state.didClose)
    #expect(state.statuses.contains(.available))
    #expect(state.sleeps.contains(.seconds(300)))
  }

  @Test("report failure cannot escape the retained task")
  func reportFailureIsBestEffort() async {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { nil },
      recorder: BrewCommandTelemetryRecorder.userOrigin(directory: directory),
      status: .handoffUnavailable,
      report: { _ in throw ObservationTestError.failed },
      sleep: { _ in try await Task.sleep(for: .milliseconds(2)) }
    )
    let task = Task { await runtime.run() }
    for _ in 0..<10 { await Task.yield() }
    task.cancel()
    await task.value
  }

  @Test("unavailable lifecycle status reports without binding a receiver")
  func unavailableLifecycleStatusDoesNotBind() async {
    let state = RuntimeState()
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: {
        state.markClosed()
        return nil
      },
      recorder: BrewCommandTelemetryRecorder.userOrigin(
        directory: URL(fileURLWithPath: NSTemporaryDirectory())
      ),
      status: .externalManagerPresent,
      report: { status in
        state.record(status: status)
        return nil
      },
      sleep: { _ in try await Task.sleep(for: .milliseconds(2)) }
    )

    let task = Task { await runtime.run() }
    for _ in 0..<10 { await Task.yield() }
    task.cancel()
    await task.value

    #expect(!state.didClose)
    #expect(state.statuses.contains(.externalManagerPresent))
  }

  @Test("cancellation removes the fixed receiver socket")
  func cancellationRemovesSocket() async throws {
    let path = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent(UUID().uuidString).path
    let socket = try BrewCommandObservationSocket(path: path)
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { socket.makeReceiver() },
      recorder: BrewCommandTelemetryRecorder.userOrigin(
        directory: URL(fileURLWithPath: NSTemporaryDirectory())
      ),
      status: .available,
      report: { _ in nil },
      sleep: { _ in try await Task.sleep(for: .milliseconds(2)) }
    )
    #expect(FileManager.default.fileExists(atPath: path))

    let task = Task { await runtime.run() }
    for _ in 0..<10 { await Task.yield() }
    task.cancel()
    await task.value

    #expect(!FileManager.default.fileExists(atPath: path))
  }

  @Test("owner disable purges and a later accepted probe rebinds")
  func ownerDisableThenReenableRebinds() async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let recorder = BrewCommandTelemetryRecorder.userOrigin(directory: directory)
    recorder.record(observation: .init(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    ))
    let state = RebindState()
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { state.makeReceiver() },
      recorder: recorder,
      status: .available,
      report: { status in state.report(status) },
      sleep: { _ in try await Task.sleep(for: .milliseconds(1)) }
    )

    let task = Task { await runtime.run() }
    for _ in 0..<500 where state.receiverCount < 2 {
      try await Task.sleep(for: .milliseconds(1))
    }
    task.cancel()
    await task.value

    #expect(state.receiverCount == 2)
    #expect(state.closedCount == 2)
    #expect(state.statuses.prefix(2) == [.available, .available])
    #expect(recorder.snapshot().counters.isEmpty)
  }

  @Test("owner disable serializes behind a drained batch and purges it durably")
  func ownerDisableSerializesDrainAndPurge() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let recorder = BrewCommandTelemetryRecorder.userOrigin(directory: directory)
    let barrier = ReceiverBarrier()
    let receiver = BrewCommandObservationReceiver(receive: { buffer in
      guard barrier.beginOneReceive() else { return -1 }
      barrier.waitForRelease()
      buffer.baseAddress!.storeBytes(of: 1, as: UInt8.self)
      buffer.baseAddress!.advanced(by: 1).storeBytes(of: 0, as: UInt8.self)
      buffer.baseAddress!.advanced(by: 2).storeBytes(of: 0, as: UInt8.self)
      return 3
    })
    let state = BrewCommandObservationReceiverState(makeReceiver: { receiver })
    #expect(await state.bindIfNeeded())
    let drain = Task {
      await state.drainAndRecord(maximumDatagrams: 1, recorder: recorder)
    }
    barrier.waitUntilStarted()
    let disable = Task {
      await state.closeAndPurge(recorder: recorder)
    }
    barrier.release()
    await drain.value
    await disable.value

    #expect(recorder.snapshot().counters.isEmpty)
  }

  @Test("a failed durable purge keeps the receiver closed until a later retry succeeds")
  func failedPurgeKeepsReceiverClosed() async throws {
    let parent = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try Data("not-a-directory".utf8).write(to: parent)
    defer { try? FileManager.default.removeItem(at: parent) }
    let recorder = BrewCommandTelemetryRecorder.userOrigin(directory: parent)
    let state = RebindState()
    let receivers = BrewCommandObservationReceiverState(makeReceiver: { state.makeReceiver() })
    #expect(await receivers.bindIfNeeded())

    await receivers.closeAndPurge(recorder: recorder)
    #expect(!(await receivers.bindIfNeeded()))
    #expect(state.receiverCount == 1)

    try FileManager.default.removeItem(at: parent)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
    #expect(await receivers.reconcileAccepted(recorder: recorder))
    #expect(state.receiverCount == 2)
  }
}

private final class DatagramSequence: @unchecked Sendable {
  private let lock = NSLock()
  private var datagrams: [[UInt8]]

  init(_ datagrams: [[UInt8]]) { self.datagrams = datagrams }

  func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int {
    lock.lock(); defer { lock.unlock() }
    guard !datagrams.isEmpty else { return -1 }
    let datagram = datagrams.removeFirst()
    datagram.withUnsafeBytes { source in
      buffer.copyBytes(from: source)
    }
    return datagram.count
  }

  var remaining: Int {
    lock.lock(); defer { lock.unlock() }
    return datagrams.count
  }
}

private final class RuntimeState: @unchecked Sendable {
  private let lock = NSLock()
  private var storedStatuses: [BrewCommandUserOriginStatus] = []
  private var storedSleeps: [Duration] = []
  private var closed = false
  private var observationTaken = false

  func takeObservation() -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard !observationTaken else { return false }
    observationTaken = true
    return true
  }

  func markClosed() {
    lock.lock(); defer { lock.unlock() }
    closed = true
  }

  func record(status: BrewCommandUserOriginStatus) {
    lock.lock(); defer { lock.unlock() }
    storedStatuses.append(status)
  }

  func record(sleep: Duration) {
    lock.lock(); defer { lock.unlock() }
    storedSleeps.append(sleep)
  }

  var didClose: Bool {
    lock.lock(); defer { lock.unlock() }
    return closed
  }

  var statuses: [BrewCommandUserOriginStatus] {
    lock.lock(); defer { lock.unlock() }
    return storedStatuses
  }

  var sleeps: [Duration] {
    lock.lock(); defer { lock.unlock() }
    return storedSleeps
  }
}

private enum ObservationTestError: Error { case failed }

private final class ReceiverBarrier: @unchecked Sendable {
  private let condition = NSCondition()
  private var started = false
  private var released = false
  private var used = false

  func beginOneReceive() -> Bool {
    condition.lock(); defer { condition.unlock() }
    guard !used else { return false }
    used = true
    started = true
    condition.broadcast()
    return true
  }

  func waitUntilStarted() {
    condition.lock(); defer { condition.unlock() }
    while !started { condition.wait() }
  }

  func waitForRelease() {
    condition.lock(); defer { condition.unlock() }
    while !released { condition.wait() }
  }

  func release() {
    condition.lock(); defer { condition.unlock() }
    released = true
    condition.broadcast()
  }
}

private final class RebindState: @unchecked Sendable {
  private let lock = NSLock()
  private var made = 0
  private var closed = 0
  private var reported: [BrewCommandUserOriginStatus] = []

  func makeReceiver() -> BrewCommandObservationReceiver {
    lock.lock()
    made += 1
    lock.unlock()
    return BrewCommandObservationReceiver(receive: { _ in -1 }, close: { [weak self] in
      guard let self else { return }
      lock.lock()
      closed += 1
      lock.unlock()
    })
  }

  func report(_ status: BrewCommandUserOriginStatus) -> BrewCommandUserOriginReportOutcome {
    lock.lock(); defer { lock.unlock() }
    reported.append(status)
    return reported.count == 1 ? .ownerDisabled : .accepted
  }

  var receiverCount: Int {
    lock.lock(); defer { lock.unlock() }
    return made
  }

  var closedCount: Int {
    lock.lock(); defer { lock.unlock() }
    return closed
  }

  var statuses: [BrewCommandUserOriginStatus] {
    lock.lock(); defer { lock.unlock() }
    return reported
  }
}
