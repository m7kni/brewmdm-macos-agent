import BrewMDMBuild
import BrewMDMDiagnostics
import BrewMDMMacOSProcess
import BrewMDMProtocol
import BrewMDMXPC
import Darwin
import Foundation
import Synchronization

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
package final class BrewMDMDaemonDiagnosticsLogReader: BrewMDMDaemonDiagnosticsLogProviding, Sendable {
  private let levelSource: @Sendable (UInt64) -> AgentDiagnosticsConfigurationV1?
  private let runner: any BrewMDMDaemonLogCommandRunning
  private let subsystem: String
  private let now: @Sendable () -> UInt64
  private let reading = Mutex(false)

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
    let acquired = reading.withLock {
      guard !$0 else { return false }
      $0 = true
      return true
    }
    guard acquired else { return nil }
    defer { reading.withLock { $0 = false } }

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

/// Runs a signed-in user's forwarded `brew` request (macos-agent #440) by
/// launching the installed containment executor with one fixed argv from the
/// closed request vocabulary. The containment process takes the invocation
/// lease, verifies policy, runs Homebrew as the service account and reports;
/// the daemon passes no peer environment, path or text, and reads back only
/// the executor's one-line closed outcome. One request runs at a time; a
/// second is refused as busy rather than queued.
package final class BrewMDMDaemonLocalHomebrewRunner: BrewMDMDaemonLocalHomebrewRunning, Sendable {
  private static let outputLimit = 4096
  private let executablePath: String
  private let running = Mutex(false)

  package init() {
    executablePath =
      "/Library/Application Support/BrewMDM/BrewMDMContainment.app/Contents/MacOS/brewmdm-containment"
  }

  /// Tests substitute a harmless executable; production uses `init()`.
  init(testExecutablePath: String) {
    executablePath = testExecutablePath
  }

  package func run(_ request: BrewMDMLocalHomebrewRequest) async -> BrewMDMLocalHomebrewOutcome {
    let acquired = running.withLock {
      guard !$0 else { return false }
      $0 = true
      return true
    }
    guard acquired else { return .busy }
    defer { running.withLock { $0 = false } }
    let arguments = Self.arguments(for: request)
    let executablePath = executablePath
    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: Self.launch(executablePath: executablePath, arguments: arguments))
      }
    }
  }

  static func arguments(for request: BrewMDMLocalHomebrewRequest) -> [String] {
    switch request.action {
    case .update:
      return ["update"]
    case .upgradeAll:
      return ["upgrade"]
    case .upgrade, .install, .uninstall:
      guard let target = request.target else { return [] }
      return [request.action.rawValue, target.kind.rawValue, target.identity]
    }
  }

  static func outcome(standardOutput: Data, exitStatus: Int32) -> BrewMDMLocalHomebrewOutcome {
    let text = String(data: standardOutput, encoding: .utf8)
    if exitStatus == EXIT_FAILURE, text == HomebrewContainmentCommandPresentation.fleetLocalWritesRefusalLine + "\n" {
      return .refusedByFleetLocalWritesPolicy
    }
    // The executor's local answers, each only with its own exit status.
    switch (text, exitStatus) {
    case (HomebrewContainmentLocalAnswer.alreadyCurrent.rawValue + "\n", EXIT_SUCCESS):
      return .alreadyCurrent
    case (HomebrewContainmentLocalAnswer.notInstalled.rawValue + "\n", EXIT_FAILURE):
      return .notInstalled
    case (HomebrewContainmentLocalAnswer.refusedByPackageMirror.rawValue + "\n", EXIT_FAILURE):
      return .refusedByPackageMirror
    default:
      break
    }
    guard let line = text?.split(separator: "\n", omittingEmptySubsequences: false).first,
      let outcome = HomebrewContainmentOutcomeV1(rawValue: String(line))
    else {
      // The executor prints nothing on stdout when another containment run
      // holds the lease (EX_TEMPFAIL) or when it could not compose
      // (EX_UNAVAILABLE).
      if exitStatus == EX_TEMPFAIL { return .busy }
      return exitStatus == EX_UNAVAILABLE ? .unavailable : .failed
    }
    // The executor prints the outcome of an undelivered report, which may be
    // an earlier change's, and signals it with its own status.
    guard exitStatus != EX_TEMPFAIL else { return .recordingPending }
    switch outcome {
    case .executedContained, .executedWithAdmittedDivergence:
      return .succeeded
    case .targetDenied, .predictedMemberDenied:
      return .refusedByPolicy
    case .policyUnavailableOrCorrupt:
      return .policyUnavailable
    case .predictionUnavailableOrAmbiguous, .preStateChanged, .executionFailedContained,
      .containmentBreach, .containmentUnknown:
      return .failed
    }
  }

  private static func launch(executablePath: String, arguments: [String]) -> BrewMDMLocalHomebrewOutcome {
    guard !arguments.isEmpty else { return .failed }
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
      return .unavailable
    }
    let reader = pipe.fileHandleForReading
    var output = Data()
    while output.count < outputLimit {
      guard let chunk = try? reader.read(upToCount: outputLimit - output.count), !chunk.isEmpty else {
        break
      }
      output.append(chunk)
    }
    try? reader.close()
    process.waitUntilExit()
    return outcome(standardOutput: output, exitStatus: process.terminationStatus)
  }
}

/// Answers a signed-in user's read-only `brew` command (macos-agent #440).
/// Homebrew takes locks in the managed prefix even to read package data, so
/// the daemon runs it as the service account, in the same non-root context as
/// a remote read-only command. The request type closes the argv.
package final class BrewMDMDaemonLocalHomebrewReader: BrewMDMDaemonLocalHomebrewReading, Sendable {
  package typealias Execute = @Sendable ([String]) async throws -> HomebrewLocalReadOutput

  private static let concurrentLimit = 4
  private let execute: Execute
  private let running = Mutex(0)

  package init(
    execute: @escaping Execute = { try await MacOSHomebrewReadOnlyCommandExecutor().executeLocalRead(arguments: $0) }
  ) {
    self.execute = execute
  }

  package func read(_ request: BrewMDMLocalHomebrewRead) async -> BrewMDMLocalHomebrewReadResult {
    let acquired = running.withLock {
      guard $0 < Self.concurrentLimit else { return false }
      $0 += 1
      return true
    }
    guard acquired else { return .refused(.busy) }
    defer { running.withLock { $0 -= 1 } }
    do {
      let output = try await execute(request.arguments)
      return .answered(output: output.stdout, exitStatus: output.exitStatus)
    } catch {
      return .refused(.failed)
    }
  }
}
