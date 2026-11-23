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
    #expect(try journal.enqueue(pending) == pending)
    for revision in 1...40 {
      let item = acknowledgement(revision: UInt64(revision))
      #expect(try journal.enqueue(item) == item)
      try journal.markDelivered(acknowledgementID: item.acknowledgementId)
    }

    let entries = try readJournalEntries(directory)
    #expect(entries.filter(\.delivered).count == Self.deliveredLimit)
    #expect(entries.filter { !$0.delivered }.map(\.acknowledgement) == [pending])
    #expect(try journal.pending() == [pending])
    let retained = entries.filter(\.delivered).map(\.acknowledgement.effectiveRevision)
    #expect(retained == Array(9...40).map { UInt64($0) })

    let newest = acknowledgement(revision: 40, identifier: 9_999)
    #expect(try journal.enqueue(newest) == nil)
    #expect(try readJournalEntries(directory) == entries)
  }

  @Test("a journal file written before the retention window decodes unchanged")
  func existingJournalFileDecodes() throws {
    let directory = try makeJournalTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let legacy = [
      PolicyAcknowledgementEntry(acknowledgement: acknowledgement(revision: 1), delivered: true),
      PolicyAcknowledgementEntry(acknowledgement: acknowledgement(revision: 2), delivered: true),
      PolicyAcknowledgementEntry(acknowledgement: acknowledgement(revision: 3), delivered: false),
    ]
    let path = directory.appendingPathComponent(Self.recordName)
    try legacyJournalBytes(legacy).write(to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)

    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    #expect(try journal.pending() == [legacy[2].acknowledgement])
    #expect(try journal.enqueue(acknowledgement(revision: 1, identifier: 7_001)) == nil)
    #expect(try readJournalEntries(directory) == legacy)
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

/// The on-disk frame: magic, four-byte big-endian payload length, JSON, SHA-256 of all before it.
private func legacyJournalBytes(_ entries: [PolicyAcknowledgementEntry]) throws -> Data {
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
  func enqueue(
    _: PolicyApplicationAcknowledgementV1
  ) throws -> PolicyApplicationAcknowledgementV1? {
    throw PolicyApplicationAcknowledgementDeliveryError.unavailable
  }

  func pending() throws -> [PolicyApplicationAcknowledgementV1] { [] }
  func markDelivered(acknowledgementID _: String) throws {}
}

private struct JournalSessionAcquirer: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential {
    try DeviceSessionCredential(bytes: Data(0 ..< 32))
  }
}

private struct JournalTransport: PolicyApplicationAcknowledgementTransport {
  func policyApplicationAcknowledgement(
    body _: Data, credential _: DeviceSessionCredential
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
