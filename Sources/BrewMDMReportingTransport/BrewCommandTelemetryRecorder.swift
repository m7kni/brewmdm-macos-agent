import BrewMDMProtocol
import Foundation

/// Bounded aggregate telemetry for commands executed by BrewMDM. It never
/// retains command arguments or package names: only protocol vocabulary keys.
public final class BrewCommandTelemetryRecorder: @unchecked Sendable {
  private struct State: Codable {
    var windowStartedAt: Date
    var truncated: Bool
    var counters: [String: Counter]
  }
  private struct Counter: Codable {
    var subcommand: BrewMDMBrewSubcommand
    var argumentShape: BrewMDMBrewArgumentShape
    var invocationCount: UInt64
    var lastRunAt: Date
  }

  private let url: URL
  private let lock = NSLock()
  private let now: @Sendable () -> Date
  private var state: State
  private var mutationVersion: UInt64 = 0
  private var lastTruncationVersion: UInt64?

  fileprivate struct ReportSnapshot: Sendable {
    fileprivate let telemetry: BrewCommandTelemetryV1
    fileprivate let version: UInt64
    fileprivate let endedAt: Date
  }

  public init(directory: URL, filename: String = "brew-command-telemetry.v1.json", now: @escaping @Sendable () -> Date = Date.init) {
    self.url = directory.appendingPathComponent(filename)
    self.now = now
    let current = now()
    self.state = Self.load(from: url) ?? State(windowStartedAt: current, truncated: false, counters: [:])
  }

  /// User-origin state is intentionally physically distinct from commands the
  /// daemon executes, so the latter can never make the PATH stream look live.
  public static func userOrigin(directory: URL, now: @escaping @Sendable () -> Date = Date.init) -> BrewCommandTelemetryRecorder {
    BrewCommandTelemetryRecorder(
      directory: directory,
      filename: "brew-command-user-origin-telemetry.v1.json",
      now: now
    )
  }

  public func record(observation: BrewCommandObservationV1) {
    record(command: observation.subcommand.rawValue, arguments: Self.arguments(for: observation.argumentShape))
  }

  /// Records a command best-effort. A local telemetry write failure is dropped
  /// telemetry and cannot affect the caller's command execution.
  public func record(command: String, arguments: [String]) {
    lock.lock(); defer { lock.unlock() }
    mutationVersion &+= 1
    let subcommand = BrewMDMBrewSubcommand(rawValue: command) ?? .other
    let shape = Self.argumentShape(arguments)
    let key = "\(subcommand.rawValue)|\(shape.rawValue)"
    let current = now()
    if var counter = state.counters[key] {
      counter.invocationCount &+= 1
      counter.lastRunAt = current
      state.counters[key] = counter
    } else if state.counters.count < Int(BrewCommandTelemetryLimitsV1.maximumCounterRecords) {
      state.counters[key] = Counter(subcommand: subcommand, argumentShape: shape, invocationCount: 1, lastRunAt: current)
    } else {
      state.truncated = true
      lastTruncationVersion = mutationVersion
    }
    try? persist()
  }

  /// Records the fixed containment CLI shape only when execution reached the
  /// real package-manager process. The internal package-kind argument is not a
  /// package target and therefore does not turn one target into a multiple-
  /// package telemetry shape.
  public func recordContainmentInvocation(
    commandArguments: [String],
    outcome: HomebrewContainmentOutcomeV1
  ) {
    guard commandArguments.count == 3 else { return }
    switch outcome {
    case .executedContained, .executedWithAdmittedDivergence,
      .executionFailedContained, .containmentBreach, .containmentUnknown:
      record(command: commandArguments[0], arguments: [commandArguments[2]])
    case .policyUnavailableOrCorrupt, .targetDenied,
      .predictionUnavailableOrAmbiguous, .predictedMemberDenied,
      .preStateChanged:
      return
    }
  }

  public func snapshot() -> BrewCommandTelemetryV1 {
    lock.lock(); defer { lock.unlock() }
    return snapshot(endedAt: now())
  }

  fileprivate func reportSnapshot() -> ReportSnapshot {
    lock.lock(); defer { lock.unlock() }
    let endedAt = now()
    return ReportSnapshot(
      telemetry: snapshot(endedAt: endedAt),
      version: mutationVersion,
      endedAt: endedAt
    )
  }

  private func snapshot(endedAt: Date) -> BrewCommandTelemetryV1 {
    return BrewCommandTelemetryV1(
      windowStartedAt: Self.timestamp(state.windowStartedAt),
      windowEndedAt: Self.timestamp(endedAt),
      truncated: state.truncated,
      counters: state.counters.values.map {
        BrewCommandCounterV1(subcommand: $0.subcommand, argumentShape: $0.argumentShape, invocationCount: $0.invocationCount, lastRunAt: Self.timestamp($0.lastRunAt))
      }.sorted { ($0.subcommand.rawValue, $0.argumentShape.rawValue) < ($1.subcommand.rawValue, $1.argumentShape.rawValue) }
    )
  }

  public func discardReportedSnapshot() {
    try? purge()
  }

  /// Purges the complete local window only after the empty state is durable.
  /// Callers which use this for an Owner disable must keep the receiver closed
  /// until this succeeds.
  public func purge() throws {
    lock.lock(); defer { lock.unlock() }
    let previous = state
    state = State(windowStartedAt: now(), truncated: false, counters: [:])
    do {
      try persist()
      mutationVersion &+= 1
      lastTruncationVersion = nil
    } catch {
      state = previous
      throw error
    }
  }

  /// Removes only counters represented by the acknowledged snapshot. Records
  /// appended while the request was in flight remain in the active window.
  fileprivate func acknowledge(_ report: ReportSnapshot) throws {
    lock.lock(); defer { lock.unlock() }
    let previous = state
    for acknowledged in report.telemetry.counters {
      let key = "\(acknowledged.subcommand.rawValue)|\(acknowledged.argumentShape.rawValue)"
      guard var current = state.counters[key] else { continue }
      if current.invocationCount <= acknowledged.invocationCount {
        state.counters.removeValue(forKey: key)
      } else {
        current.invocationCount -= acknowledged.invocationCount
        state.counters[key] = current
      }
    }
    state.truncated = lastTruncationVersion.map { $0 > report.version } ?? false
    state.windowStartedAt = state.counters.isEmpty && !state.truncated ? now() : report.endedAt
    do {
      try persist()
    } catch {
      state = previous
      throw error
    }
  }

  private static func argumentShape(_ arguments: [String]) -> BrewMDMBrewArgumentShape {
    guard !arguments.isEmpty else { return .none }
    let flags = arguments.filter { $0.hasPrefix("-") }.count
    let values = arguments.count - flags
    switch (flags, values) {
    case (_, 0): return .flagsOnly
    case (0, 1): return .singlePackage
    case (0, _): return .multiplePackages
    default: return .mixed
    }
  }

  private static func arguments(for shape: BrewMDMBrewArgumentShape) -> [String] {
    switch shape {
    case .none: []
    case .flagsOnly: ["-"]
    case .singlePackage: ["value"]
    case .multiplePackages: ["value", "value"]
    case .mixed: ["-", "value"]
    }
  }

  private static func load(from url: URL) -> State? {
    guard let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(State.self, from: data), decoded.counters.count <= Int(BrewCommandTelemetryLimitsV1.maximumCounterRecords) else { return nil }
    return decoded
  }

  private func persist() throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONEncoder().encode(state)
    try data.write(to: url, options: .atomic)
  }

  private static func timestamp(_ value: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: value)
  }
}

public struct BrewCommandTelemetryReportClient: Sendable {
  private let recorder: BrewCommandTelemetryRecorder
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport

  public init(recorder: BrewCommandTelemetryRecorder, sessionAcquirer: any DeviceSessionAcquiring, transport: any AgentHTTPTransport) {
    self.recorder = recorder
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
  }

  /// Uses the existing authenticated session transport. Failure is deliberately
  /// best effort: callers retain the local aggregate and continue execution.
  public func reportBestEffort() async {
    let report = recorder.reportSnapshot()
    guard let body = try? JSONEncoder().encode(report.telemetry),
      (try? BrewCommandTelemetryProtocolV1.decode(body)) != nil,
      let credential = try? await sessionAcquirer.acquireSession(),
      let response = try? await transport.commandAnalytics(body: body, credential: credential),
      response.statusCode == 204, response.body.isEmpty
    else { return }
    try? recorder.acknowledge(report)
  }
}

public enum BrewCommandUserOriginStatus: String, Sendable {
  case externalManagerPresent = "external-manager-present"
  case collisionCheckUnavailable = "collision-check-unavailable"
  case shimAbsent = "shim-absent"
  case shimInvalid = "shim-invalid"
  case handoffUnavailable = "handoff-unavailable"
  case available
}

public enum BrewCommandUserOriginReportOutcome: Equatable, Sendable {
  case accepted
  case ownerDisabled
}

public struct BrewCommandUserOriginReportClient: Sendable {
  private let recorder: BrewCommandTelemetryRecorder
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport

  public init(recorder: BrewCommandTelemetryRecorder, sessionAcquirer: any DeviceSessionAcquiring, transport: any AgentHTTPTransport) {
    self.recorder = recorder
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
  }

  public func reportBestEffort(status: BrewCommandUserOriginStatus) async -> BrewCommandUserOriginReportOutcome? {
    guard let credential = try? await sessionAcquirer.acquireSession(),
      let statusBody = try? JSONEncoder().encode(["status": status.rawValue]),
      let statusResponse = try? await transport.userOriginCommandAnalyticsStatus(body: statusBody, credential: credential)
    else { return nil }
    if statusResponse.statusCode == 409, statusResponse.body.isEmpty { return .ownerDisabled }
    guard statusResponse.statusCode == 204, statusResponse.body.isEmpty else { return nil }
    guard status == .available else { return .accepted }
    let report = recorder.reportSnapshot()
    guard let body = try? JSONEncoder().encode(report.telemetry),
      (try? BrewCommandTelemetryProtocolV1.decode(body)) != nil,
      let response = try? await transport.userOriginCommandAnalytics(body: body, credential: credential)
    else { return nil }
    if response.statusCode == 409, response.body.isEmpty { return .ownerDisabled }
    guard response.statusCode == 204, response.body.isEmpty else { return nil }
    guard (try? recorder.acknowledge(report)) != nil else { return nil }
    return .accepted
  }
}
