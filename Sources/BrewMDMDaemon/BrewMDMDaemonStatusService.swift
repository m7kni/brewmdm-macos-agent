import BrewMDMBuild
import BrewMDMDiagnostics
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation

/// Runs the system log reader on behalf of the daemon status XPC. The daemon is the only component that
/// launches it: the companion app and the CLI ask the daemon for the excerpt instead.
protocol BrewMDMDaemonLogCommandRunning: Sendable {
  /// Returns at most `maximumBytes` of standard output, or nil when the command could not be run or
  /// failed. A read that reaches the byte bound or the time bound is stopped and returns what it has.
  func run(arguments: [String], maximumBytes: Int, timeout: TimeInterval) -> Data?
}

/// A fixed executable, a closed argument list built by the caller, no shell, no standard input, no
/// environment from the peer, and two hard bounds: bytes read and wall-clock time. The time bound is
/// enforced on the read itself, so a child that never closes its output cannot hold the daemon past it.
struct BrewMDMDaemonLogProcessRunner: BrewMDMDaemonLogCommandRunning {
  private let executablePath: String

  init() {
    executablePath = "/usr/bin/log"
  }

  /// Tests substitute a harmless executable to prove the two bounds; production uses `init()`.
  init(testExecutablePath: String) {
    executablePath = testExecutablePath
  }

  func run(arguments: [String], maximumBytes: Int, timeout: TimeInterval) -> Data? {
    guard maximumBytes > 0, timeout > 0 else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      return nil
    }

    let reader = pipe.fileHandleForReading
    let descriptor = reader.fileDescriptor
    let deadline = Date().addingTimeInterval(timeout)
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    var timedOut = false
    while data.count < maximumBytes {
      let remaining = deadline.timeIntervalSinceNow
      if remaining <= 0 {
        timedOut = true
        break
      }
      var pending = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      let ready = poll(&pending, 1, Int32(min(remaining * 1000 + 1, 1000)))
      if ready == 0 { continue }
      if ready < 0 {
        if errno == EINTR { continue }
        break
      }
      let count = read(descriptor, &buffer, min(buffer.count, maximumBytes - data.count))
      if count > 0 {
        data.append(buffer, count: count)
      } else if count == 0 {
        break
      } else if errno != EINTR && errno != EAGAIN {
        break
      }
    }
    let reachedByteBound = data.count >= maximumBytes
    Self.stop(process)
    try? reader.close()

    // A stopped read is still a bounded, usable excerpt. Any other non-zero exit is a failure.
    guard process.terminationStatus == 0 || reachedByteBound || timedOut else { return nil }
    return data
  }

  /// Asks the child to stop, and kills it when it has not within two seconds, so the wait cannot hang.
  private static func stop(_ process: Process) {
    if process.isRunning { process.terminate() }
    var waited = 0.0
    while process.isRunning, waited < 2 {
      Thread.sleep(forTimeInterval: 0.02)
      waited += 0.02
    }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    process.waitUntilExit()
  }
}

/// Builds the daemon status XPC's log excerpt: the diagnostics level from the service home, a bounded
/// read of the agent subsystem, and the closed-vocabulary redaction. One read runs at a time; a request
/// that arrives while another is running is refused rather than queued, so a client cannot stack
/// process launches.
package final class BrewMDMDaemonDiagnosticsLogReader: BrewMDMDaemonDiagnosticsLogProviding, @unchecked Sendable {
  private let levelSource: @Sendable (UInt64) -> AgentDiagnosticsConfigurationV1?
  private let runner: any BrewMDMDaemonLogCommandRunning
  private let subsystem: String
  private let now: @Sendable () -> UInt64
  private let lock = NSLock()
  private var reading = false

  package init(subsystem: String = BrewMDMAgentBuild.variant.productIdentifierPrefix) {
    let store = DarwinDiagnosticsLevelStore()
    levelSource = { now in try? store.read(now: now) }
    runner = BrewMDMDaemonLogProcessRunner()
    self.subsystem = subsystem
    now = { UInt64(max(0, Date().timeIntervalSince1970.rounded(.down))) }
  }

  init(
    levelSource: @escaping @Sendable (UInt64) -> AgentDiagnosticsConfigurationV1?,
    runner: any BrewMDMDaemonLogCommandRunning,
    subsystem: String,
    now: @escaping @Sendable () -> UInt64
  ) {
    self.levelSource = levelSource
    self.runner = runner
    self.subsystem = subsystem
    self.now = now
  }

  /// The most verbose of the three component floors, or `info` when no live configuration exists.
  func currentLevel() -> BrewMDMDaemonDiagnosticsLevel {
    let instant = now()
    guard let configuration = levelSource(instant) else { return .info }
    let levels = AgentDiagnosticsProtocolV1.effectiveLevels(configuration, now: instant)
    return .highest(
      [levels.daemon, levels.containment, levels.rootHelper].compactMap {
        BrewMDMDaemonDiagnosticsLevel(rawValue: $0.rawValue)
      })
  }

  static func arguments(
    level: BrewMDMDaemonDiagnosticsLevel,
    subsystem: String
  ) -> [String] {
    [
      "show", "--predicate", "subsystem == \"\(subsystem)\"",
      "--last", "\(BrewMDMDaemonDiagnosticsLogLimits.lookbackHours)h", "--style", "compact",
    ] + (level == .debug ? ["--debug"] : level == .info ? ["--info"] : [])
  }

  package func diagnosticsLog() -> BrewMDMDaemonDiagnosticsLogExcerpt? {
    lock.lock()
    guard !reading else {
      lock.unlock()
      return nil
    }
    reading = true
    lock.unlock()
    defer {
      lock.lock()
      reading = false
      lock.unlock()
    }

    let level = currentLevel()
    let output = runner.run(
      arguments: Self.arguments(level: level, subsystem: subsystem),
      maximumBytes: BrewMDMDaemonDiagnosticsLogLimits.maximumExcerptUTF8Bytes,
      timeout: BrewMDMDaemonDiagnosticsLogLimits.maximumReadSeconds
    )
    // The runner already stops at the byte bound; cap again so a runner that overshoots still cannot
    // produce an oversize excerpt.
    let text =
      output.map {
        BrewMDMDiagnosticsLogRedaction.redacted(
          Self.lossyUTF8String(
            $0.prefix(BrewMDMDaemonDiagnosticsLogLimits.maximumExcerptUTF8Bytes)
          ))
      } ?? ""
    return try? BrewMDMDaemonDiagnosticsLogExcerpt(level: level, text: text)
  }

  /// Decodes log bytes as UTF-8, replacing each invalid sequence with U+FFFD, so a byte-bound cut
  /// in a multi-byte character or a stray byte in the log never discards the whole excerpt.
  private static func lossyUTF8String(_ bytes: some Sequence<UInt8>) -> String {
    var scalars = String.UnicodeScalarView()
    var iterator = bytes.makeIterator()
    var decoder = UTF8()
    while true {
      switch decoder.decode(&iterator) {
      case .scalarValue(let scalar): scalars.append(scalar)
      case .error: scalars.append("\u{FFFD}")
      case .emptyInput: return String(scalars)
      }
    }
  }
}

/// One serial, memory-only view on one authenticated XPC connection.
package final class BrewMDMDaemonNoticeViewOwner: BrewMDMDaemonNoticeServing, @unchecked Sendable {
  private struct Entry: Sendable {
    let serverID: String
    var receipt: BrewMDMNoticeReceiptState
  }

  private enum Work: Sendable {
    case refresh
    case report(UUID, Entry, CompanionNoticesReceiptEventV1)
  }

  private enum Output: Sendable {
    case snapshot(Data, [UUID: Entry])
    case receipt(Data, UUID, Entry)
    case unavailable
  }

  private enum State {
    case ready([UUID: Entry])
    case working(Task<Void, Never>, [UUID: Entry], sending: Bool)
    case closed
  }

  private let custodian: BrewMDMEnrollmentCustodian
  private let peer: BrewMDMDaemonNoticePeer
  private let owner = UUID()
  private let lock = NSLock()
  private var state = State.ready([:])

  package init(custodian: BrewMDMEnrollmentCustodian, peer: BrewMDMDaemonNoticePeer) {
    self.custodian = custodian
    self.peer = peer
  }

  package func refresh(_ reply: BrewMDMNoticeReply) {
    start(handle: nil, acknowledge: false, reply: reply)
  }

  package func report(_ handle: UUID, acknowledge: Bool, reply: BrewMDMNoticeReply) {
    start(handle: handle, acknowledge: acknowledge, reply: reply)
  }

  private func start(handle: UUID?, acknowledge: Bool, reply: BrewMDMNoticeReply) {
    let started = lock.withLock {
      guard case .ready(let entries) = state else { return false }
      let work: Work
      if let handle {
        guard let entry = entries[handle],
              acknowledge ? entry.receipt.displayed && !entry.receipt.acknowledged : !entry.receipt.displayed
        else { return false }
        work = .report(handle, entry, acknowledge ? .acknowledged : .displayed)
      } else {
        work = .refresh
      }
      // Never retain a previous refresh's handle map while fetching its replacement.
      let task = Task { await self.run(work, reply: reply) }
      state = .working(task, handle == nil ? [:] : entries, sending: false)
      return true
    }
    if !started { reply.send(nil) }
  }

  private func run(_ work: Work, reply: BrewMDMNoticeReply) async {
    do {
      let scope = try await custodian.claimNoticeView(
        owner: owner, isLive: { [weak self] in self?.isLive == true },
        invalidate: { [weak self] in self?.disconnect() }
      )
      guard isLive else { return }
      let session = try await custodian.acquireBoundSession(for: scope)
      guard beginHTTP() else { return }
      let output: Output
      do {
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: session.origin)
        switch work {
        case .refresh:
          let packet = try await transport.queryCompanionNotices(
            for: peer.localUser, credential: session.credential
          )
          output = Self.project(packet)
        case .report(let handle, var entry, let event):
          let receipt = try await transport.reportCompanionNotice(
            entry.serverID, event: event, for: peer.localUser, credential: session.credential
          )
          entry.receipt = .init(displayed: true, acknowledged: receipt.acknowledgedAt != nil)
          output = BrewMDMNoticeXPCPayload.encode(entry.receipt).map {
            .receipt($0, handle, entry)
          } ?? .unavailable
        }
      } catch AgentOperationAuthenticationError.unauthorized {
        await custodian.invalidateSession(rejectedCredential: session.credential)
        disconnect()
        return
      } catch {
        output = .unavailable
      }
      try await custodian.publishNoticeResult(owner: owner, scope: scope) {
        self.complete(output, reply: reply)
      }
    } catch {
      disconnect()
    }
  }

  private static func project(_ packet: CompanionNoticesQueryResponseV1) -> Output {
    var handles: [UUID: Entry] = [:]
    var messages: [BrewMDMNoticeSnapshot.Message] = []
    var seen: Set<String> = []
    for message in packet.messages {
      let handle = UUID()
      guard seen.insert(message.id).inserted, handles[handle] == nil else { return .unavailable }
      let row = BrewMDMNoticeSnapshot.Message(handle: handle, message: message)
      handles[handle] = Entry(serverID: message.id, receipt: row.receipt)
      messages.append(row)
    }
    guard let bytes = BrewMDMNoticeXPCPayload.encode(BrewMDMNoticeSnapshot(messages: messages, packet: packet))
    else { return .unavailable }
    return .snapshot(bytes, handles)
  }

  private func beginHTTP() -> Bool {
    lock.withLock {
      guard case .working(let task, let entries, false) = state else { return false }
      state = .working(task, entries, sending: true)
      return true
    }
  }

  private func complete(_ output: Output, reply: BrewMDMNoticeReply) {
    lock.withLock {
      guard case .working(_, var entries, true) = state else { return }
      switch output {
      case .snapshot(let bytes, let replacement):
        state = .ready(replacement)
        reply.send(bytes)
      case .receipt(let bytes, let handle, let entry):
        entries[handle] = entry
        state = .ready(entries)
        reply.send(bytes)
      case .unavailable:
        state = .ready(entries)
        reply.send(nil)
      }
    }
  }

  private var isLive: Bool {
    lock.withLock {
      if case .closed = state { return false }
      return true
    }
  }

  private func disconnect() {
    close()
    peer.invalidate()
  }

  package func close() {
    let previous = lock.withLock {
      let previous = state
      state = .closed
      return previous
    }
    if case .closed = previous { return }
    // Do not cancel custody while this view may be leading a mint shared by
    // other daemon consumers. A late credential cannot pass beginHTTP().
    if case .working(let task, _, true) = previous { task.cancel() }
    Task { [custodian, owner] in await custodian.releaseNoticeView(owner: owner) }
  }
}
