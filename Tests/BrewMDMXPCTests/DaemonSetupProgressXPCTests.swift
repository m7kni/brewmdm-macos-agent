import BrewMDMXPC
import Foundation
import Testing

@Suite("Setup progress on the existing daemon status channel")
struct DaemonSetupProgressXPCTests {
  @Test("A plain status poll stays local; only a requested enrolled read carries progress")
  func statusProgressRoundTrip() async throws {
    let expected = try BrewMDMSetupProgress.decodeServerResponse(Data(Self.serverResponse.utf8))
    let reader = SetupProgressReaderFixture(progress: expected)
    let enrolled = BrewMDMDaemonStatusService(
      provider: SetupStatusProvider(state: .enrolled),
      readSetupProgress: { await reader.read() }
    )
    let starting = BrewMDMDaemonStatusService(
      provider: SetupStatusProvider(state: .starting),
      readSetupProgress: { await reader.read() }
    )
    let plain = try await statusReply(from: enrolled, includeSetupProgress: false)
    #expect(plain.snapshot.state == .enrolled)
    #expect(plain.setupProgress == nil)
    let notEnrolled = try await statusReply(from: starting, includeSetupProgress: true)
    #expect(notEnrolled.setupProgress == nil)
    #expect(await reader.reads == 0)

    let enriched = try await statusReply(from: enrolled, includeSetupProgress: true)
    #expect(enriched.setupProgress == expected)
    #expect(await reader.reads == 1)
  }

  @Test("A response missing the software row cannot imply that setup is done")
  func incompleteProgressIsUnavailable() {
    let missingSoftware = Self.serverResponse.replacingOccurrences(
      of: #"{"task":"software","state":"waiting","nextStep":"request-inventory","evidencedAt":null}"#,
      with: #"{"task":"policy","state":"done","nextStep":"none","evidencedAt":null}"#
    )
    #expect(throws: BrewMDMDaemonStatusClientError.invalidReply) {
      try BrewMDMSetupProgress.decodeServerResponse(Data(missingSoftware.utf8))
    }
  }

  private static let serverResponse = """
    {
      "readAt":"2026-01-01T00:00:05Z",
      "tasks":[
        {"task":"enrolment","state":"done","nextStep":"none","evidencedAt":"2026-01-01T00:00:02Z"},
        {"task":"agent","state":"unknown","nextStep":"check-agent","evidencedAt":null},
        {"task":"policy","state":"unknown","nextStep":"review-policy","evidencedAt":null},
        {"task":"software","state":"waiting","nextStep":"request-inventory","evidencedAt":null}
      ]
    }
    """

  private func statusReply(
    from service: BrewMDMDaemonStatusService,
    includeSetupProgress: Bool
  ) async throws -> BrewMDMDaemonStatusReply {
    let request = BrewMDMDaemonStatusXPCRequest(
      requestIdentifier: UUID(), includeSetupProgress: includeSetupProgress
    )
    let requestData = try NSKeyedArchiver.archivedData(withRootObject: request, requiringSecureCoding: true)
    let decodedRequest = try NSKeyedUnarchiver.unarchivedObject(
      ofClass: BrewMDMDaemonStatusXPCRequest.self, from: requestData
    )
    let wireRequest = try #require(decodedRequest)
    let replyData: Data = try await withCheckedThrowingContinuation { continuation in
      service.status(wireRequest) { reply in
        continuation.resume(with: Result {
          try NSKeyedArchiver.archivedData(withRootObject: reply, requiringSecureCoding: true)
        })
      }
    }
    let decodedReply = try NSKeyedUnarchiver.unarchivedObject(
      ofClass: BrewMDMDaemonStatusXPCReply.self, from: replyData
    )
    let wireReply = try #require(decodedReply)
    let reply = wireReply.reply
    _ = try BrewMDMDaemonStatusReplyValidator.validate(reply, for: request.requestIdentifier)
    return reply
  }
}

private struct SetupStatusProvider: BrewMDMDaemonStatusProviding {
  let state: BrewMDMDaemonStatusState

  func daemonStatus() -> BrewMDMDaemonStatusSnapshot { .init(state: state) }
}

private actor SetupProgressReaderFixture {
  let progress: BrewMDMSetupProgress
  private(set) var reads = 0

  init(progress: BrewMDMSetupProgress) { self.progress = progress }

  func read() -> BrewMDMSetupProgress {
    reads += 1
    return progress
  }
}
