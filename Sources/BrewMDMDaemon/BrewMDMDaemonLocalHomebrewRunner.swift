import BrewMDMProtocol
import BrewMDMXPC
import Darwin
import Foundation
import Synchronization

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
    guard let text = String(data: standardOutput, encoding: .utf8),
      let line = text.split(separator: "\n", omittingEmptySubsequences: false).first,
      let outcome = HomebrewContainmentOutcomeV1(rawValue: String(line))
    else {
      // The executor prints nothing on stdout when it could not compose,
      // including when another containment run holds the lease.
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
