import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Darwin policy application acknowledgement journal")
struct DarwinPolicyApplicationAcknowledgementJournalTests {
  private static let recordName = "policy-application-acknowledgements.v1"
  private static let deliveredLimit = 32

  @Test("delivered history stays bounded, keeps pending entries and still suppresses recent duplicates")
  func deliveredHistoryIsBounded() throws {
    let directory = try makeJournalTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)

    let pending = acknowledgement(revision: 1_000)
    #expect(try journal.enqueue(.init(pending)) == .init(pending))
    for revision in 1...40 {
      let item = acknowledgement(revision: UInt64(revision))
      #expect(try journal.enqueue(.init(item)) == .init(item))
      try journal.markDelivered(acknowledgementID: item.acknowledgementId)
    }

    let entries = try readJournalEntries(directory)
    #expect(entries.filter(\.delivered).count == Self.deliveredLimit)
    #expect(entries.filter { !$0.delivered }.map(\.acknowledgement) == [pending])
    #expect(try journal.pending() == [.init(pending)])
    let retained = entries.filter(\.delivered).map(\.acknowledgement.effectiveRevision)
    #expect(retained == Array(9...40).map { UInt64($0) })

    let newest = acknowledgement(revision: 40, identifier: 9_999)
    #expect(try journal.enqueue(.init(newest)) == nil)
    #expect(try readJournalEntries(directory) == entries)
  }

  @Test("delivery-ID entries past the retention window never fill the payload cap")
  func deliveryIDEntriesStayWithinPayloadCap() throws {
    let directory = try makeJournalTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let cap = Int(PolicyApplicationAcknowledgementLimitsV1.outerIngressBytes) * 4_096

    let pending = acknowledgement(revision: 1_000)
    #expect(try journal.enqueue(.init(pending)) == .init(pending))
    for revision in 1...80 {
      let item = acknowledgement(revision: UInt64(revision))
      let delivery = try #require(PolicyDeliveryID(
        wireValue: String(format: "b0000000-0000-4000-8000-%012d", revision)
      ))
      let report = PolicyAcknowledgementReport(item, deliveryID: delivery)
      #expect(try journal.enqueue(report) == report, "enqueue \(revision) must not be refused")
      try journal.markDelivered(acknowledgementID: item.acknowledgementId)
    }

    let bytes = try Data(contentsOf: directory.appendingPathComponent(Self.recordName))
    #expect(bytes.count - 12 - SHA256.Digest.byteCount <= cap)
    let entries = try readJournalEntries(directory)
    #expect(entries.filter { !$0.delivered }.map(\.acknowledgement) == [pending])
    let retained = entries.filter(\.delivered).map(\.acknowledgement.effectiveRevision)
    #expect(retained.last == 80)
    #expect(retained == retained.sorted())
    #expect(try journal.pending() == [.init(pending)])
  }

  @Test("a journal file written before the retention window decodes unchanged")
  func existingJournalFileDecodes() throws {
    let directory = try makeJournalTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let legacy = [
      LegacyJournalEntry(acknowledgement: acknowledgement(revision: 1), delivered: true),
      LegacyJournalEntry(acknowledgement: acknowledgement(revision: 2), delivered: true),
      LegacyJournalEntry(acknowledgement: acknowledgement(revision: 3), delivered: false),
    ]
    let path = directory.appendingPathComponent(Self.recordName)
    let original = try legacyJournalBytes(legacy)
    try original.write(to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)

    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    #expect(try journal.pending() == [.init(legacy[2].acknowledgement)])
    #expect(try journal.enqueue(.init(acknowledgement(revision: 1, identifier: 7_001))) == nil)
    #expect(try Data(contentsOf: path) == original)

    let delivery = try #require(PolicyDeliveryID(wireValue: "b0000000-0000-4000-8000-000000000001"))
    let newReport = PolicyAcknowledgementReport(acknowledgement(revision: 3, identifier: 7_003), deliveryID: delivery)
    #expect(try journal.enqueue(newReport) == newReport)
    let restarted = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    #expect(try restarted.pending() == [.init(legacy[2].acknowledgement), newReport])
    let entries = try readJournalEntries(directory)
    #expect(entries.prefix(3).map(\.acknowledgement) == legacy.map(\.acknowledgement))
    #expect(entries.prefix(3).allSatisfy { $0.deliveryID == nil })
  }

  @Test func staleDeliveryRemovalLeavesNoDeliveredTombstone() throws {
    let directory = try makeJournalTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let delivery = try #require(PolicyDeliveryID(wireValue: "b0000000-0000-4000-8000-000000000001"))
    let stale = PolicyAcknowledgementReport(acknowledgement(revision: 1), deliveryID: delivery)
    let legacy = PolicyAcknowledgementReport(acknowledgement(revision: 1, identifier: 2))
    let delivered = PolicyAcknowledgementReport(acknowledgement(revision: 2, identifier: 3), deliveryID: delivery)
    _ = try journal.enqueue(stale)
    _ = try journal.enqueue(legacy)
    _ = try journal.enqueue(delivered)
    try journal.markDelivered(acknowledgementID: delivered.acknowledgement.acknowledgementId)

    for report in [stale, delivered, legacy] {
      try journal.retireStaleDelivery(acknowledgementID: report.acknowledgement.acknowledgementId)
    }
    let entries = try readJournalEntries(directory)
    #expect(entries.filter(\.delivered).map(\.report) == [delivered])
    #expect(entries.filter { !$0.delivered }.map(\.report) == [legacy])
  }

  @Test("a rate limit holds the backlog and new acknowledgements across refreshes")
  func rateLimitPausesAcknowledgements() async throws {
    let directory = try makeJournalTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let server = RateLimitedAcknowledgementServer()
    func reporter(after seconds: TimeInterval) -> PolicyApplicationAcknowledgementReporter {
      PolicyApplicationAcknowledgementReporter(
        sessionAcquirer: JournalSessionAcquirer(), transport: server, journal: journal,
        now: { Date(timeIntervalSince1970: 1_785_753_600 + seconds) }, logger: { _ in }
      )
    }
    _ = try journal.enqueue(.init(acknowledgement(revision: 1)))
    _ = try journal.enqueue(.init(acknowledgement(revision: 2)))

    await reporter(after: 0).flushPending()
    await reporter(after: 119).recordAndDeliver(effectiveRevision: 3, outcome: .applied, reason: nil)
    await reporter(after: 119).flushPending()
    #expect(await server.revisions == [1])
    #expect(try journal.pending().map(\.acknowledgement.effectiveRevision) == [1, 2, 3])

    await reporter(after: 120).flushPending()
    #expect(await server.revisions == [1, 1, 2, 3])
    #expect(try journal.pending().isEmpty)
  }

  @Test("a refused journal write makes recordAndDeliver log the existing failed event")
  func refusedJournalWriteIsLogged() async {
    let logger = JournalLogRecorder()
    let reporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: JournalSessionAcquirer(),
      transport: JournalTransport(),
      journal: RefusingJournal(),
      logger: { logger.record($0) }
    )

    await reporter.recordAndDeliver(effectiveRevision: 5, outcome: .applied, reason: nil)

    #expect(logger.events == [.failed])
  }
}

private func acknowledgement(
  revision: UInt64,
  identifier: Int? = nil
) -> PolicyApplicationAcknowledgementV1 {
  let suffix = String(format: "%012d", identifier ?? Int(revision))
  return PolicyApplicationAcknowledgementV1(
    acknowledgementId: "123e4567-e89b-42d3-a456-\(suffix)",
    effectiveRevision: revision,
    outcome: .applied,
    reason: nil,
    occurredAt: "2026-08-03T10:40:02.000Z"
  )
}

private func makeJournalTestDirectory() throws -> URL {
  let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    .appendingPathComponent("brewmdm-policy-ack-journal-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(
    at: directory, withIntermediateDirectories: false,
    attributes: [.posixPermissions: 0o700]
  )
  guard chown(directory.path, geteuid(), getegid()) == 0,
    chmod(directory.path, S_IRWXU) == 0
  else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
  return directory
}

private struct LegacyJournalEntry: Encodable {
  let acknowledgement: PolicyApplicationAcknowledgementV1
  let delivered: Bool
}

/// The on-disk frame: magic, four-byte big-endian payload length, JSON, SHA-256 of all before it.
private func legacyJournalBytes(_ entries: [LegacyJournalEntry]) throws -> Data {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys]
  let payload = try encoder.encode(entries)
  var body = Data("BMDMPAA1".utf8)
  let length = UInt32(payload.count)
  body.append(contentsOf: [
    UInt8((length >> 24) & 0xff), UInt8((length >> 16) & 0xff),
    UInt8((length >> 8) & 0xff), UInt8(length & 0xff),
  ])
  body.append(payload)
  body.append(contentsOf: SHA256.hash(data: body))
  return body
}

private func readJournalEntries(_ directory: URL) throws -> [PolicyAcknowledgementEntry] {
  let bytes = try Data(contentsOf: directory.appendingPathComponent("policy-application-acknowledgements.v1"))
  let payload = bytes.dropFirst(12).dropLast(SHA256.Digest.byteCount)
  return try JSONDecoder().decode([PolicyAcknowledgementEntry].self, from: Data(payload))
}

private struct RefusingJournal: PolicyApplicationAcknowledgementJournal {
  let backoff = PolicyAcknowledgementBackoff()

  func enqueue(_: PolicyAcknowledgementReport) throws -> PolicyAcknowledgementReport? {
    throw PolicyApplicationAcknowledgementDeliveryError.unavailable
  }

  func pending() throws -> [PolicyAcknowledgementReport] { [] }
  func markDelivered(acknowledgementID _: String) throws {}
  func retireStaleDelivery(acknowledgementID _: String) throws {}
}

private struct JournalSessionAcquirer: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential {
    try DeviceSessionCredential(bytes: Data(0 ..< 32))
  }
}

private actor RateLimitedAcknowledgementServer: PolicyApplicationAcknowledgementTransport {
  private(set) var revisions: [UInt64] = []

  func policyApplicationAcknowledgement(
    body: Data, deliveryID _: PolicyDeliveryID?, credential _: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    let report = try PolicyApplicationAcknowledgementProtocolV1.decode(body)
    revisions.append(report.effectiveRevision)
    if revisions.count == 1 {
      return AgentHTTPResponse(statusCode: 429, retryAfter: "120", body: Data())
    }
    return AgentHTTPResponse(
      statusCode: 200, retryAfter: nil,
      body: Data(#"{"status":"committed","receivedAt":"2026-08-03T10:42:00Z"}"#.utf8)
    )
  }
}

private struct JournalTransport: PolicyApplicationAcknowledgementTransport {
  func policyApplicationAcknowledgement(
    body _: Data, deliveryID _: PolicyDeliveryID?, credential _: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.transportFailed
  }
}

private final class JournalLogRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [PolicyApplicationAcknowledgementDeliveryLogEvent] = []

  var events: [PolicyApplicationAcknowledgementDeliveryLogEvent] { lock.withLock { stored } }

  func record(_ event: PolicyApplicationAcknowledgementDeliveryLogEvent) {
    lock.withLock { stored.append(event) }
  }
}
