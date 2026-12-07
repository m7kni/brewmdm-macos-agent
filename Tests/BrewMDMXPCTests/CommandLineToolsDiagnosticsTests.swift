import BrewMDMXPC
import Foundation
import os
import Testing

@Suite("Command Line Tools diagnostics")
struct CommandLineToolsDiagnosticsTests {
  @Test(arguments: ["installed", "installed-without-receipt", "not-installed", "undetermined"])
  func reportsToolsOnlyInDiagnostics(example: String) async throws {
    let state: BrewMDMCommandLineToolsStatus.State = switch example {
    case "not-installed": .notInstalled
    case "undetermined": .undetermined
    default: .installed
    }
    let version = example == "installed" ? "26.1.0.0.1.1760670222" : nil
    let observation = try #require(BrewMDMCommandLineToolsStatus(state: state, version: version))
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let service = BrewMDMDaemonStatusService(
      provider: StatusFixture(),
      diagnosticsCommandLineTools: {
        reads.withLock { $0 += 1 }
        return observation
      }
    )
    let plain = try await readStatus(from: service, diagnostics: false)
    #expect(plain.commandLineTools == nil)
    #expect(reads.withLock { $0 } == 0)
    let requested = try await readStatus(from: service, diagnostics: true)
    #expect(requested.snapshot.state == .starting)
    let reported = try #require(requested.commandLineTools)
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
      diagnosticsCommandLineTools: { observation }
    )
    let identifier = UUID()
    let archive = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
      service.status(.init(requestIdentifier: identifier, includeDiagnosticsLog: true)) { reply in
        continuation.resume(with: Result {
          try NSKeyedArchiver.archivedData(withRootObject: reply, requiringSecureCoding: true)
        })
      }
    }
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
      diagnosticsCommandLineTools: {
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

  private func readStatus(
    from service: BrewMDMDaemonStatusService, diagnostics: Bool
  ) async throws -> BrewMDMDaemonStatusReply {
    let request = BrewMDMDaemonStatusXPCRequest(
      requestIdentifier: UUID(), includeDiagnosticsLog: diagnostics
    )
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
