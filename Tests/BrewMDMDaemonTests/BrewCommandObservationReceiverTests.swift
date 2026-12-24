import BrewMDMReportingTransport
import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization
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

  @Test("fixed socket drains a bounded unprivileged record without directory mutation access")
  func fixedSocketAllowsUnprivilegedObservation() throws {
    #expect(BrewCommandObservationSocket.defaultPath == BrewCommandObservationV1.socketPath)
    var template = Array("/tmp/brewmdm-observer.XXXXXX".utf8CString)
    let createdPath = template.withUnsafeMutableBufferPointer { buffer -> String? in
      guard let created = mkdtemp(buffer.baseAddress) else { return nil }
      return String(cString: created)
    }
    guard let createdPath else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let directory = URL(fileURLWithPath: createdPath, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    guard chmod(directory.path, 0o771) == 0 else {
      throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
    let path = directory.appendingPathComponent("command-observation.v1.sock").path
    let socket = try BrewCommandObservationSocket(path: path)
    defer { socket.close() }
    var socketMetadata = stat()
    #expect(lstat(path, &socketMetadata) == 0)
    #expect(socketMetadata.st_mode & 0o777 == 0o666)
    var directoryMetadata = stat()
    #expect(lstat(directory.path, &directoryMetadata) == 0)
    #expect(directoryMetadata.st_mode & 0o777 == 0o771)
    #expect(directoryMetadata.st_mode & 0o003 == 0o001)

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
    let bytes: [UInt8] = [1, 0, 0]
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
    #expect(socket.makeReceiver().drain() == [.init(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    )])
  }

  @Test("service and unrelated observer identities share only datagram send authority")
  func fixedSocketSeparatesServiceAndObserverAuthorities() throws {
    guard geteuid() == 0 else { return }
    let serviceUserID: uid_t = 62_001
    let serviceGroupID: gid_t = 62_001
    let observerUserID: uid_t = 62_002
    let observerGroupID: gid_t = 62_002
    var template = Array("/tmp/brewmdm-identities.XXXXXX".utf8CString)
    let createdPath = template.withUnsafeMutableBufferPointer { buffer -> String? in
      guard let created = mkdtemp(buffer.baseAddress) else { return nil }
      return String(cString: created)
    }
    guard let createdPath else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let directory = URL(fileURLWithPath: createdPath, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    guard chown(directory.path, 0, serviceGroupID) == 0,
          chmod(directory.path, 0o771) == 0
    else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let socketPath = directory.appendingPathComponent(
      "command-observation.v1.sock"
    ).path
    let createdPathname = directory.appendingPathComponent("observer-created").path
    let renamedPathname = directory.appendingPathComponent("observer-renamed.sock").path

    var ready = [Int32](repeating: -1, count: 2)
    var release = [Int32](repeating: -1, count: 2)
    guard ready.withUnsafeMutableBufferPointer({ pipe($0.baseAddress!) }) == 0,
          release.withUnsafeMutableBufferPointer({ pipe($0.baseAddress!) }) == 0
    else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer {
      for descriptor in ready + release where descriptor >= 0 { Darwin.close(descriptor) }
    }

    let servicePID = brewMDMTestFork()
    guard servicePID >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    if servicePID == 0 {
      Darwin.close(ready[0])
      Darwin.close(release[1])
      guard dropTestIdentity(userID: serviceUserID, groupID: serviceGroupID),
            let socket = bindTestDatagramSocket(at: socketPath)
      else { _exit(10) }
      var signal: UInt8 = 1
      guard Darwin.write(ready[1], &signal, 1) == 1 else { _exit(11) }
      guard Darwin.read(release[0], &signal, 1) == 1 else { _exit(12) }
      var bytes = [UInt8](repeating: 0, count: 3)
      let received = bytes.withUnsafeMutableBytes {
        recv(socket, $0.baseAddress, $0.count, 0)
      }
      Darwin.close(socket)
      _exit(received == 3 && bytes == [1, 0, 0] ? 0 : 13)
    }
    Darwin.close(ready[1]); ready[1] = -1
    Darwin.close(release[0]); release[0] = -1
    var signal: UInt8 = 0
    guard Darwin.read(ready[0], &signal, 1) == 1 else {
      _ = waitForTestChild(servicePID)
      throw ObservationIdentityTestError.serviceDidNotBind
    }

    let observerPID = brewMDMTestFork()
    guard observerPID >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    if observerPID == 0 {
      guard dropTestIdentity(userID: observerUserID, groupID: observerGroupID),
            sendTestDatagram([1, 0, 0], to: socketPath)
      else { _exit(20) }
      let created = open(createdPathname, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      if created >= 0 { Darwin.close(created); _exit(21) }
      guard rename(socketPath, renamedPathname) != 0 else { _exit(22) }
      guard unlink(socketPath) != 0 else { _exit(23) }
      _exit(0)
    }

    #expect(waitForTestChild(observerPID) == 0)
    signal = 1
    #expect(Darwin.write(release[1], &signal, 1) == 1)
    #expect(waitForTestChild(servicePID) == 0)
    var metadata = stat()
    #expect(lstat(directory.path, &metadata) == 0)
    #expect(metadata.st_uid == 0)
    #expect(metadata.st_gid == serviceGroupID)
    #expect(metadata.st_mode & 0o777 == 0o771)
  }

  @Test("an idle receiver sleeps only for its report deadline")
  func idleReceiverHasNoDrainTimer() async {
    let state = RuntimeState()
    let events = AsyncStream.makeStream(of: Void.self)
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { BrewCommandObservationReceiver(receive: { _ in -1 }) },
      recorder: BrewCommandTelemetryRecorder.userOrigin(directory: FileManager.default.temporaryDirectory),
      status: .available,
      report: { _ in nil },
      jitter: { _ in 0 },
      sleep: { delay in
        state.record(sleep: delay)
        events.continuation.yield()
        if state.sleeps.count >= 5 { try await Task.sleep(for: delay) }
      })
    let task = Task { await runtime.run() }
    let timeout = finishAfterFiveSeconds(events.continuation)
    defer { timeout.cancel() }
    var sleeps = events.stream.makeAsyncIterator()
    for _ in 0..<5 {
      guard await sleeps.next() != nil else { break }
    }
    task.cancel()
    await task.value
    #expect(state.sleeps.count >= 5)
    #expect(state.sleeps.allSatisfy { $0 == .seconds(300) })
  }

  @Test("a datagram wakes the receiver while the reporting task is asleep")
  func datagramWakesReceiver() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = BrewCommandTelemetryRecorder.userOrigin(directory: directory)
    let state = RuntimeState()
    var pair: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0)
    let input = pair[0]
    defer { Darwin.close(input); Darwin.close(pair[1]) }
    let events = AsyncStream.makeStream(of: ReceiverEvent.self)
    let receiver = BrewCommandObservationReceiver(
      readDescriptor: input,
      receive: { buffer in
        let count = Darwin.recv(input, buffer.baseAddress, buffer.count, MSG_DONTWAIT)
        if count > 0 { events.continuation.yield(.received) }
        return count
      })
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { receiver }, recorder: recorder, status: .available, report: { _ in nil },
      jitter: { _ in 0 },
      sleep: { delay in
        state.record(sleep: delay)
        events.continuation.yield(.sleeping)
        try await Task.sleep(for: delay)
      })
    let task = Task { await runtime.run() }
    let timeout = finishAfterFiveSeconds(events.continuation)
    defer { timeout.cancel() }
    var iterator = events.stream.makeAsyncIterator()
    let first = await iterator.next()
    #expect(first == .sleeping)
    let bytes: [UInt8] = [1, 0, 0]
    #expect(bytes.withUnsafeBytes { Darwin.send(pair[1], $0.baseAddress, $0.count, 0) } == 3)
    let second = await iterator.next()
    #expect(second == .received)
    // Joining the runtime also joins the synchronous drain and recorder write.
    task.cancel()
    await task.value
    #expect(state.sleeps == [.seconds(300)])
    #expect(recorder.snapshot().counters.first?.invocationCount == 1)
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
      jitter: { _ in 0 },
      sleep: { duration in
        state.record(sleep: duration)
        try await Task.sleep(for: .milliseconds(2))
      }
    )

    let task = Task { await runtime.run() }
    // The socket and report tasks run independently. Cancelling as soon as
    // one completes can prevent the other from getting its first turn.
    let deadline = ContinuousClock.now + .seconds(5)
    while (recorder.snapshot().counters.isEmpty || state.sleeps.isEmpty) && ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(1))
    }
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
    let declined = RuntimeSurfaceDeclineState()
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
      sleep: { _ in try await Task.sleep(for: .milliseconds(2)) },
      reportRuntimeSurfaceDecline: { status in declined.record(status) }
    )

    let task = Task { await runtime.run() }
    // Cancelling before the reporting task's first pass skips its report, so
    // wait for the report itself rather than a count of scheduler yields.
    let deadline = ContinuousClock.now + .seconds(10)
    while state.statuses.isEmpty, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(1))
    }
    task.cancel()
    await task.value

    #expect(!state.didClose)
    #expect(state.statuses.contains(.externalManagerPresent))
    #expect(declined.statuses == [.externalManagerPresent])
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

  @Test("the running daemon binds after the installer repairs an unavailable collision check")
  func runtimeRecoversAfterProbeRepair() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let statusBox = ShimStatusBox(.collisionCheckUnavailable)
    let state = RuntimeState()
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: {
        #expect(statusBox.current == .available)
        return BrewCommandObservationReceiver(receive: { _ in -1 }, close: { state.markClosed() })
      },
      recorder: BrewCommandTelemetryRecorder.userOrigin(directory: directory),
      statusProvider: { statusBox.current },
      report: { status in
        state.record(status: status)
        if status == .collisionCheckUnavailable { statusBox.set(.available) }
        return .accepted
      },
      sleep: { _ in try await Task.sleep(for: .milliseconds(1)) }
    )
    let task = Task { await runtime.run() }
    let deadline = ContinuousClock.now + .seconds(10)
    while !state.statuses.contains(.available), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(1))
    }
    task.cancel()
    await task.value
    #expect(state.statuses.prefix(3) == [.collisionCheckUnavailable, .handoffUnavailable, .available])
    #expect(state.didClose)
  }

  @Test("post-startup shim tamper closes the socket, purges counters and reports unavailable")
  func runtimeDetectsShimInvalidAfterStartup() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = BrewCommandTelemetryRecorder.userOrigin(directory: directory)
    recorder.record(observation: .init(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    ))
    let statusBox = ShimStatusBox(.available)
    let state = RuntimeState()
    let declined = RuntimeSurfaceDeclineState()
    let receiver = BrewCommandObservationReceiver(
      receive: { _ in -1 },
      close: { state.markClosed() }
    )
    let runtime = BrewCommandObservationRuntime(
      makeReceiver: { receiver },
      recorder: recorder,
      statusProvider: { statusBox.current },
      report: { status in
        state.record(status: status)
        if status == .available {
          statusBox.set(.shimInvalid)
        }
        return .accepted
      },
      sleep: { _ in try await Task.sleep(for: .milliseconds(1)) },
      reportRuntimeSurfaceDecline: { status in declined.record(status) }
    )

    let task = Task { await runtime.run() }
    let deadline = ContinuousClock.now + .seconds(10)
    while !state.statuses.contains(.shimInvalid), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(1))
    }
    task.cancel()
    await task.value

    #expect(state.didClose)
    #expect(state.statuses.contains(.available))
    #expect(state.statuses.contains(.shimInvalid))
    #expect(declined.statuses == [.shimInvalid])
    #expect(recorder.snapshot().counters.isEmpty)
  }
}

private final class ShimStatusBox: Sendable {
  private let value: Mutex<BrewCommandUserOriginStatus>

  init(_ initial: BrewCommandUserOriginStatus) {
    value = Mutex(initial)
  }

  var current: BrewCommandUserOriginStatus {
    value.withLock { $0 }
  }

  func set(_ next: BrewCommandUserOriginStatus) {
    value.withLock { $0 = next }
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

private final class RuntimeSurfaceDeclineState: @unchecked Sendable {
  private let lock = NSLock()
  private var recordedStatuses: [BrewCommandUserOriginStatus] = []

  func record(_ status: BrewCommandUserOriginStatus) {
    lock.lock(); defer { lock.unlock() }
    recordedStatuses.append(status)
  }

  var statuses: [BrewCommandUserOriginStatus] {
    lock.lock(); defer { lock.unlock() }
    return recordedStatuses
  }
}

private enum ReceiverEvent: Sendable { case sleeping, received }

private func finishAfterFiveSeconds<Event: Sendable>(
  _ continuation: AsyncStream<Event>.Continuation
) -> Task<Void, Never> {
  Task {
    do { try await Task.sleep(for: .seconds(5)) } catch { return }
    continuation.finish()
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

private enum ObservationIdentityTestError: Error { case serviceDidNotBind }

@_silgen_name("fork")
private func brewMDMTestFork() -> pid_t

private func dropTestIdentity(userID: uid_t, groupID: gid_t) -> Bool {
  var group = groupID
  return withUnsafePointer(to: &group) { setgroups(1, $0) } == 0
    && setgid(groupID) == 0
    && setuid(userID) == 0
}

private func bindTestDatagramSocket(at path: String) -> Int32? {
  let descriptor = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
  guard descriptor >= 0 else { return nil }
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
  guard copied < MemoryLayout.size(ofValue: address.sun_path) else {
    Darwin.close(descriptor)
    return nil
  }
  let result = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  guard result == 0, chmod(path, 0o666) == 0 else {
    Darwin.close(descriptor)
    return nil
  }
  return descriptor
}

private func sendTestDatagram(_ bytes: [UInt8], to path: String) -> Bool {
  let descriptor = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
  guard descriptor >= 0 else { return false }
  defer { Darwin.close(descriptor) }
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
  guard copied < MemoryLayout.size(ofValue: address.sun_path) else { return false }
  return bytes.withUnsafeBytes { payload in
    withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        sendto(
          descriptor,
          payload.baseAddress,
          payload.count,
          0,
          $0,
          socklen_t(MemoryLayout<sockaddr_un>.size)
        ) == payload.count
      }
    }
  }
}

private func waitForTestChild(_ processID: pid_t) -> Int32 {
  var status: Int32 = -1
  guard waitpid(processID, &status, 0) == processID else { return -1 }
  return status
}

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
