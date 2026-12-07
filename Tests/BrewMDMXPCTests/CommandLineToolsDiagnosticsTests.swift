@testable import BrewMDMXPC
import Foundation
import os
import Testing

@Suite("Command Line Tools diagnostics")
struct CommandLineToolsDiagnosticsTests {
  @Test(arguments: ["installed", "installed-without-receipt", "not-installed", "incomplete", "undetermined"])
  func reportsToolsOnlyOnExplicitRequest(example: String) async throws {
    let rawState = example == "installed-without-receipt" ? "installed" : example
    let state = try #require(BrewMDMCommandLineToolsStatus.State(rawValue: rawState))
    let version = example == "installed" ? "26.1.0.0.1.1760670222" : nil
    let observation = try #require(BrewMDMCommandLineToolsStatus(state: state, version: version))
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let service = BrewMDMDaemonStatusService(
      provider: StatusFixture(),
      readCommandLineTools: {
        reads.withLock { $0 += 1 }
        return observation
      }
    )
    let plain = try await readStatus(from: service)
    #expect(plain.snapshot.state == .starting)
    #expect(reads.withLock { $0 } == 0)
    let identifier = UUID()
    let archive = try await readTools(from: service, identifier: identifier)
    let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: BrewMDMCommandLineToolsXPCReply.self, from: archive)
    let reply = try #require(decoded)
    let observationReply = try reply.observation(for: identifier)
    let reported = try #require(observationReply)
    #expect(reads.withLock { $0 } == 1)
    #expect(reported.state == state)
    #expect(reported.version == version)
    #expect(reported.path == (state == .installed ? "/Library/Developer/CommandLineTools" : nil))
  }

  @Test func toolsReplyContainsOnlyRequestedFacts() async throws {
    let observation = try #require(BrewMDMCommandLineToolsStatus(state: .installed, version: "26.1"))
    let service = BrewMDMDaemonStatusService(
      provider: try EnrollmentFixture(),
      diagnosticsLog: LogFixture(),
      diagnosticsPolicyRevision: { 19 },
      readCommandLineTools: { observation }
    )
    let archive = try await readTools(from: service, identifier: UUID())
    let keys = try archiveRootKeys(archive)
    #expect(keys == ["$class", "requestIdentifier", "state", "version"])
  }

  @Test func legacyDiagnosticsRepliesWithoutWaitingForToolsProbe() async throws {
    let releaseProbe = DispatchSemaphore(value: 0)
    defer { releaseProbe.signal() }
    let service = BrewMDMDaemonStatusService(
      provider: try EnrollmentFixture(),
      diagnosticsLog: LogFixture(),
      diagnosticsPolicyRevision: { 19 },
      readCommandLineTools: {
        _ = releaseProbe.wait(timeout: .now() + .seconds(10))
        return nil
      }
    )
    let identifier = UUID()
    let (replies, replySink) = AsyncStream<BrewMDMDaemonStatusReply>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let deadline = Task {
      try? await Task.sleep(for: .seconds(3))
      replySink.finish()
    }
    defer { deadline.cancel() }
    DispatchQueue.global(qos: .utility).async {
      service.status(.init(requestIdentifier: identifier, includeDiagnosticsLog: true)) { reply in
        replySink.yield(reply.reply)
        replySink.finish()
      }
    }
    var iterator = replies.makeAsyncIterator()
    let received = await iterator.next()
    let reply = try #require(received, "legacy diagnostics waited for the stalled tools probe")
    #expect(reply.requestIdentifier == identifier)
    #expect(reply.diagnosticsLog?.text == "event=daemon-started")
    #expect(reply.appliedPolicyRevision == 19)
    #expect(reply.snapshot.state == .awaitingApproval)
  }

  private func archiveRootKeys(_ archive: Data) throws -> Set<String> {
    let decoded = try PropertyListSerialization.propertyList(from: archive, format: nil)
    let plist = try #require(decoded as? [String: Any])
    let objects = try #require(plist["$objects"] as? [Any])
    let root = objects.compactMap { $0 as? [String: Any] }.first { $0["requestIdentifier"] != nil }
    return Set(try #require(root).keys)
  }

  @Test func missingObservationStaysUnavailableAndMismatchedReplyIsRefused() async throws {
    let identifier = UUID()
    let service = BrewMDMDaemonStatusService(provider: StatusFixture())
    let archive = try await readTools(from: service, identifier: identifier)
    let keys = try archiveRootKeys(archive)
    #expect(keys == ["$class", "requestIdentifier"])
    let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: BrewMDMCommandLineToolsXPCReply.self, from: archive)
    let reply = try #require(decoded)
    #expect(try reply.observation(for: identifier) == nil)
    #expect(throws: BrewMDMDaemonStatusClientError.replyMismatch) {
      try reply.observation(for: UUID())
    }
  }

  @Test(arguments: [
    "missing-identifier", "unknown-state", "orphan-version", "invalid-version", "oversize-version",
    "incomplete-with-version",
  ])
  func refusesMalformedToolsReply(fixture: String) throws {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    if fixture != "missing-identifier" {
      archiver.encode(UUID() as NSUUID, forKey: "requestIdentifier")
    }
    if fixture != "orphan-version" {
      let state = switch fixture {
      case "unknown-state": "unexpected"
      case "incomplete-with-version": "incomplete"
      default: "installed"
      }
      archiver.encode(state as NSString, forKey: "state")
    }
    let version = switch fixture {
    case "orphan-version": "26.1"
    case "invalid-version": "26..1"
    case "oversize-version": String(repeating: "1", count: 65)
    default: "26.1"
    }
    archiver.encode(version as NSString, forKey: "version")
    let coder = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
    coder.requiresSecureCoding = true
    coder.decodingFailurePolicy = .setErrorAndReturn
    defer { coder.finishDecoding() }
    #expect(BrewMDMCommandLineToolsXPCReply(coder: coder) == nil)
  }

  private func readTools(
    from service: BrewMDMDaemonStatusService, identifier: UUID
  ) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      service.commandLineTools(identifier as NSUUID) { reply in
        continuation.resume(with: Result {
          try NSKeyedArchiver.archivedData(withRootObject: reply, requiringSecureCoding: true)
        })
      }
    }
  }

  private func readStatus(from service: BrewMDMDaemonStatusService) async throws -> BrewMDMDaemonStatusReply {
    let request = BrewMDMDaemonStatusXPCRequest(requestIdentifier: UUID())
    let data: Data = try await withCheckedThrowingContinuation { continuation in
      service.status(request) { reply in
        continuation.resume(with: Result {
          try NSKeyedArchiver.archivedData(withRootObject: reply, requiringSecureCoding: true)
        })
      }
    }
    let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: BrewMDMDaemonStatusXPCReply.self, from: data)
    let reply = try #require(decoded).reply
    _ = try BrewMDMDaemonStatusReplyValidator.validate(reply, for: request.requestIdentifier)
    return reply
  }
}

private struct EnrollmentFixture: BrewMDMDaemonStatusProviding {
  let snapshot: BrewMDMDaemonStatusSnapshot

  init() throws {
    // A valid, synthetic pending enrolment must not cross the tools-only reply.
    snapshot = try .awaitingApproval(
      verificationURI: "https://approval.example.invalid/verify",
      locatorCode: "ABCD1234",
      expiresAt: 2_000_000_000,
      locatorRotated: false
    )
  }

  func daemonStatus() -> BrewMDMDaemonStatusSnapshot { snapshot }
}

private struct LogFixture: BrewMDMDaemonDiagnosticsLogProviding {
  func diagnosticsLog() -> BrewMDMDaemonDiagnosticsLogExcerpt? {
    try? .init(level: .info, text: "event=daemon-started")
  }
}

private struct StatusFixture: BrewMDMDaemonStatusProviding {
  func daemonStatus() -> BrewMDMDaemonStatusSnapshot { .init(state: .starting) }
}
