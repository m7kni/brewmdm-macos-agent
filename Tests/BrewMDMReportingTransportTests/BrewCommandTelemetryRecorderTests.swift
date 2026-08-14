import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMReportingTransport

@Suite("Brew command telemetry recorder")
struct BrewCommandTelemetryRecorderTests {
  @Test("accepts only exact versioned user-origin handoff records")
  func exactUserOriginHandoffDecoding() {
    let accepted = BrewCommandObservationV1.decode(Data([1, 0, 0]))
    #expect(accepted?.subcommand == BrewMDMBrewSubcommand.allCases[0])
    #expect(accepted?.argumentShape == BrewMDMBrewArgumentShape.allCases[0])
    #expect(BrewCommandObservationV1.decode(Data([1, 0])) == nil)
    #expect(BrewCommandObservationV1.decode(Data([2, 0, 0])) == nil)
    #expect(BrewCommandObservationV1.decode(Data([1, 255, 0])) == nil)
    #expect(BrewCommandObservationV1.decode(Data([1, 0, 255])) == nil)
  }

  @Test("user-origin state is durable separately and contains no raw text")
  func userOriginStateIsSeparate() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = BrewCommandTelemetryRecorder.userOrigin(directory: directory)
    recorder.record(observation: .init(
      subcommand: .install,
      argumentShape: .singlePackage
    ))
    #expect(recorder.snapshot().counters.count == 1)
    let bytes = try Data(contentsOf: directory.appendingPathComponent("brew-command-user-origin-telemetry.v1.json"))
    #expect(!String(decoding: bytes, as: UTF8.self).contains("sensitive-package-name"))
  }

  @Test("uses closed vocabulary, retains no argument text, and survives restart")
  func closedVocabularyAndRestart() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = BrewCommandTelemetryRecorder(
      directory: directory,
      now: { Date(timeIntervalSince1970: 1_785_744_000) }
    )
    first.record(command: "unrecognised-command", arguments: ["sensitive-package-name"])

    let restarted = BrewCommandTelemetryRecorder(
      directory: directory,
      now: { Date(timeIntervalSince1970: 1_785_744_001) }
    )
    let snapshot = restarted.snapshot()
    #expect(snapshot.counters.count == 1)
    #expect(snapshot.counters[0].subcommand == .other)
    #expect(snapshot.counters[0].argumentShape == .singlePackage)
    #expect(snapshot.counters[0].invocationCount == 1)
    let bytes = try Data(contentsOf: directory.appendingPathComponent("brew-command-telemetry.v1.json"))
    #expect(!String(decoding: bytes, as: UTF8.self).contains("sensitive-package-name"))
  }

  @Test("bounds counters and records truncation through a long outage")
  func boundedOutage() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = BrewCommandTelemetryRecorder(directory: directory)
    let argumentSets = [[], ["package"], ["one", "two"], ["--quiet"], ["--quiet", "package"]]
    var recorded = 0
    outer: for command in BrewMDMBrewSubcommand.allCases {
      for arguments in argumentSets {
        recorder.record(command: command.rawValue, arguments: arguments)
        recorded += 1
        if recorded > Int(BrewCommandTelemetryLimitsV1.maximumCounterRecords) { break outer }
      }
    }
    let snapshot = recorder.snapshot()
    #expect(snapshot.counters.count == Int(BrewCommandTelemetryLimitsV1.maximumCounterRecords))
    #expect(snapshot.truncated)
  }

  @Test("drops a local persistence failure without throwing")
  func persistenceFailureIsBestEffort() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let blockingFile = directory.appendingPathComponent("not-a-directory")
    try Data().write(to: blockingFile)
    let recorder = BrewCommandTelemetryRecorder(directory: blockingFile)

    recorder.record(command: "install", arguments: ["package"])

    #expect(recorder.snapshot().counters[0].subcommand == .install)
  }

  @Test("containment records one typed target only after execution starts")
  func containmentExecutionShape() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = BrewCommandTelemetryRecorder(directory: directory)

    recorder.recordContainmentInvocation(
      commandArguments: ["install", "formula", "one-package"],
      outcome: .targetDenied
    )
    #expect(recorder.snapshot().counters.isEmpty)

    recorder.recordContainmentInvocation(
      commandArguments: ["install", "formula", "one-package"],
      outcome: .executionFailedContained
    )
    let counters = recorder.snapshot().counters
    #expect(counters.count == 1)
    #expect(counters[0].subcommand == .install)
    #expect(counters[0].argumentShape == .singlePackage)
    #expect(counters[0].invocationCount == 1)
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}
