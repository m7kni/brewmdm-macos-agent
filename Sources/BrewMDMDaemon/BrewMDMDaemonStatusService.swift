import BrewMDMBuild
import BrewMDMDiagnostics
import BrewMDMProtocol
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
