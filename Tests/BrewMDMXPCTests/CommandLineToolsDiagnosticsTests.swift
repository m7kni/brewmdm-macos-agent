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

private struct StatusFixture: BrewMDMDaemonStatusProviding {
  func daemonStatus() -> BrewMDMDaemonStatusSnapshot { .init(state: .starting) }
}
