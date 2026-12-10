import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("Daemon companion notices")
struct BrewMDMDaemonNoticesTests {
  @Test("only the presenting audit session can report, and a binding change revokes the old handle")
  func scopesHandlesAndKeepsPendingChangesLiteral() async throws {
    let original = try binding(device: "11111111-1111-4111-8111-111111111111")
    let replacement = try binding(device: "22222222-2222-4222-8222-222222222222")
    let edge = NoticeServiceFixture(original)
    let reader = BrewMDMDaemonNotices(
      readBinding: { await edge.binding }, query: { _, user in try await edge.query(user) },
      report: { _, request in try await edge.report(request) }, now: { Date(timeIntervalSince1970: 1_900_000_000) }
    )
    let user = BrewMDMLocalMacOSUser(uid: 501, auditSessionID: 23)
    let otherSession = BrewMDMLocalMacOSUser(uid: 501, auditSessionID: 24)
    let bytes = try #require(await reader.noticePayload(for: user))
    let snapshot = try JSONDecoder().decode(BrewMDMNoticeSnapshot.self, from: bytes)
    let message = try #require(snapshot.messages.first)
    #expect(snapshot.messages == [message])
    #expect(message.title == "Maintenance notice" && message.body == "**Lab closed** <sample>")
    #expect(message.deadlineText == "By lunchtime")
    #expect(snapshot.osUpdateState == .unknown && snapshot.osUpdates.first?.deadlineLocal == "2032-02-29T12:00:00")
    #expect(snapshot.operations.first?.packageIdentity == "example/fixtures/sample")
    #expect(snapshot.operations.first?.state == .running && snapshot.operationsTruncated)
    let payload = try #require(String(bytes: bytes, encoding: .utf8))
    #expect(!payload.contains(NoticeServiceFixture.messageID))
    #expect(!payload.contains("44444444-4444-4444-8444-444444444444"))
    #expect(await edge.queries == [.init(uid: 501, auditSessionId: 23)])

    let repeated = try #require(await reader.noticePayload(for: user))
    #expect(try JSONDecoder().decode(BrewMDMNoticeSnapshot.self, from: repeated) == snapshot)
    #expect(await reader.noticeReceiptPayload(message.id, acknowledge: false, for: otherSession) == nil)
    #expect(await edge.reports.isEmpty)

    let displayBytes = try #require(await reader.noticeReceiptPayload(message.id, acknowledge: false, for: user))
    #expect(try JSONDecoder().decode(BrewMDMNoticeReceipt.self, from: displayBytes).acknowledged == false)
    let ackBytes = try #require(await reader.noticeReceiptPayload(message.id, acknowledge: true, for: user))
    let ack = try JSONDecoder().decode(BrewMDMNoticeReceipt.self, from: ackBytes)
    #expect(ack.acknowledged)
    let replay = try #require(await reader.noticeReceiptPayload(message.id, acknowledge: true, for: user))
    #expect(try JSONDecoder().decode(BrewMDMNoticeReceipt.self, from: replay) == ack)
    let reports = await edge.reports
    #expect(reports.map(\.event) == [.displayed, .acknowledged, .acknowledged])
    #expect(reports.allSatisfy { $0.messageId == NoticeServiceFixture.messageID && $0.localUser.auditSessionId == 23 })

    await edge.rebind(replacement)
    #expect(await reader.noticeReceiptPayload(message.id, acknowledge: true, for: user) == nil)
    #expect(await edge.reports == reports)
    let newBytes = try #require(await reader.noticePayload(for: user))
    let newSnapshot = try JSONDecoder().decode(BrewMDMNoticeSnapshot.self, from: newBytes)
    #expect(newSnapshot.messages.first?.id != message.id)

    let displaced = BrewMDMDaemonNotices(
      readBinding: { await edge.binding },
      query: { _, user in
        let packet = try await edge.query(user)
        await edge.rebind(original)
        return packet
      }, report: { _, request in try await edge.report(request) }
    )
    #expect(await displaced.noticePayload(for: user) == nil)
  }

  private func binding(device: String) throws -> BrewMDMEnrollmentBinding {
    try .init(
      origin: "https://device.example.invalid", instanceID: "33333333-3333-4333-8333-333333333333",
      deviceID: device, keyID: "66666666-6666-4666-8666-666666666666",
      keyFingerprint: Data(repeating: 7, count: 32), deviceAuthorityVersion: 1,
      expectedPolicyKeyEpoch: nil, platform: "macos", homebrewPrefix: "/opt/homebrew"
    )
  }
}

private actor NoticeServiceFixture {
  static let messageID = "55555555-5555-4555-8555-555555555555"
  private(set) var binding: BrewMDMEnrollmentBinding
  private(set) var queries: [CatalogueLocalMacOSUserV1] = []
  private(set) var reports: [CompanionNoticesReceiptRequestV1] = []

  init(_ binding: BrewMDMEnrollmentBinding) { self.binding = binding }

  func rebind(_ replacement: BrewMDMEnrollmentBinding) { binding = replacement }

  func query(_ user: CatalogueLocalMacOSUserV1) throws -> CompanionNoticesQueryResponseV1 {
    queries.append(user)
    return try CompanionNoticesProtocolV1.decodeQueryResponse(Data(#"""
    {"schemaVersion":1,"messages":[
      {"id":"55555555-5555-4555-8555-555555555555","title":"Maintenance notice","body":"**Lab closed** <sample>",
       "deadlineText":"By lunchtime","sentAt":"2032-02-28T00:00:00Z","expiresAt":"2032-03-02T00:00:00.123456789Z",
       "displayed":false,"acknowledged":false},
      {"id":"77777777-7777-4777-8777-777777777777","title":"Expired notice","body":"Past deadline",
       "deadlineText":null,"sentAt":"2000-02-28T00:00:00Z","expiresAt":"2000-03-02T00:00:00Z",
       "displayed":false,"acknowledged":false}],"messagesTruncated":false,
     "pendingChanges":{"osUpdateState":"unknown","operationsTruncated":true,
       "osUpdates":[{"targetOsVersion":"99.1","targetBuildVersion":null,"deadlineLocal":"2032-02-29T12:00:00"}],
       "operations":[{"id":"44444444-4444-4444-8444-444444444444","action":"upgrade","packageKind":"formula",
         "packageIdentity":"example/fixtures/sample","state":"running","notBefore":null,"expiresAt":"2000-02-27T12:00:00Z"}]}}
    """#.utf8))
  }

  func report(_ request: CompanionNoticesReceiptRequestV1) throws -> CompanionNoticesReceiptV1 {
    reports.append(request)
    let displayedAt = "2032-02-29T12:00:00Z"
    return .init(messageId: Self.messageID, displayedAt: displayedAt,
                 acknowledgedAt: request.event == .acknowledged ? displayedAt : nil)
  }
}
