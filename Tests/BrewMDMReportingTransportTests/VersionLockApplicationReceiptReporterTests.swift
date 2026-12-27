import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMPolicy
@testable import BrewMDMReportingTransport

@Suite("Version-lock application receipt reporter")
struct VersionLockApplicationReceiptReporterTests {
  @Test("v3 assignment consumption refuses an unsupported capability and retains the assignment")
  func consumesOnlySupportedV3Assignment() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let protocolRoot = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
      .map { URL(fileURLWithPath: $0) }
      ?? root.appendingPathComponent(".build/checkouts/brewmdm-protocol")
    let source = try Data(
      contentsOf: protocolRoot.appendingPathComponent(
        "vectors/valid/effective-policy-v2.json"))
    let document = try #require(try JSONSerialization.jsonObject(with: source) as? [String: Any])
    var bundle = try #require(document["bundle"] as? [String: Any])
    var payload = try #require(bundle["payload"] as? [String: Any])
    bundle["schemaId"] = "urn:brewmdm:protocol:effective-policy:v3"
    bundle["protocolVersion"] = 3
    payload["schemaRevision"] = "brewmdm.effective-policy/v3"
    payload["versionLockAssignment"] = [
      "schemaId": "urn:brewmdm:protocol:version-lock-assignment:v1", "schemaVersion": 1,
      "semantic": "advisory-desired-state",
      "requiredConsumerCapability": "version-locking-visibility/v1",
      "effectiveRevision": try #require(bundle["effectiveRevision"]),
      "manifestDigest": String(repeating: "a", count: 64), "snapshotId": "snapshot-1",
      "issuedAt": "2026-09-06T12:00:00Z",
    ]
    let typed = try JSONDecoder().decode(
      EffectivePolicyPayloadV3.self,
      from: JSONSerialization.data(withJSONObject: payload))
    let canonical = try VersionLockProtocolV1.canonicalEffectivePolicyPayloadV3(typed)
    bundle["payload"] = payload
    bundle["canonicalPayloadLength"] = canonical.count
    bundle["canonicalPayloadSha256"] = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: canonical)))
    let encoded = try JSONSerialization.data(withJSONObject: bundle)
    #expect(throws: VersionLockProtocolError.self) {
      try VersionLockProtocolV1.decodeEffectivePolicyV3(encoded, capabilities: [])
    }
    let consumed = try TolerantEffectivePolicyEnvelope.decode(encoded)
    #expect(consumed.versionLockAssignment?.manifestDigest == String(repeating: "a", count: 64))
    #expect(consumed.envelope.effectiveRevision == typed.versionLockAssignment?.effectiveRevision)
  }

  @Test("signs the exact v1 preimage, normalizes high-S, and sends the frozen endpoint request")
  func signsAndSendsCanonicalReceipt() async throws {
    let key = P256.Signing.PrivateKey()
    let directory = try makeVersionLockReceiptTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
    let transport = VersionLockReceiptTransport(response: .success(Self.validResponse))
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: VersionLockReceiptSessionAcquirer(),
      transport: transport,
      journal: journal,
      identity: try Self.identity(for: key),
      signingKey: VersionLockReceiptSigningKey(key: key, returnsHighS: true),
      now: { Self.date },
      receiptID: { "30000000-0000-4000-8000-000000000001" }
    )

    await reporter.recordAndDeliver(
      assignment: try Self.assignment(), outcome: .applied, reason: nil
    )

    #expect(try journal.pending().isEmpty)
    let receipt = try VersionLockProtocolV1.decodeReceipt(try #require(transport.bodies.first))
    #expect(receipt.signature.purpose == "version-lock-application-receipt-v1")
    #expect(receipt.signature.domain == "brewmdm version-lock-application-receipt v1")
    #expect(receipt.signature.algorithm == "p256-sha256-p1363")
    #expect(
      try VersionLockProtocolV1.verifyReceipt(
        receipt,
        publicKey: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
          key.publicKey.x963Representation)
      ))
  }

  @Test("a durable signed receipt survives temporary failure and retries unchanged bytes after restart",
    arguments: [429, 503, nil] as [Int?])
  func restartRetryRetainsExactSignedEnvelope(statusCode: Int?) async throws {
    let key = P256.Signing.PrivateKey()
    let directory = try makeVersionLockReceiptTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
    let failure: Result<AgentHTTPResponse, AgentHTTPTransportError> = statusCode.map {
      .success(.init(statusCode: $0, retryAfter: "10", body: Data()))
    } ?? .failure(.transportFailed)
    let first = VersionLockReceiptTransport(response: failure)
    let identity = try Self.identity(for: key)
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: VersionLockReceiptSessionAcquirer(), transport: first, journal: journal,
      identity: identity, signingKey: VersionLockReceiptSigningKey(key: key), now: { Self.date },
      receiptID: { "30000000-0000-4000-8000-800000000001" }
    )
    await reporter.recordAndDeliver(
      assignment: try Self.assignment(), outcome: .failed, reason: "state-unavailable")
    let persisted = try #require(journal.pending().first)
    #expect(first.bodies == [persisted])

    let restarted = DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
    let second = VersionLockReceiptTransport(response: .success(Self.validResponse))
    let retry = VersionLockApplicationReceiptReporter(
      sessionAcquirer: VersionLockReceiptSessionAcquirer(), transport: second, journal: restarted,
      identity: identity, signingKey: VersionLockReceiptSigningKey(key: key), now: { Self.date }
    )
    await retry.flushPending()

    #expect(second.bodies == [persisted])
    #expect(try restarted.pending().isEmpty)
  }

  @Test("a version-lock receipt retries a rejected session once", arguments: [true, false])
  func retriesUnauthorizedOnce(acceptsRefreshedSession: Bool) async throws {
    let key = P256.Signing.PrivateKey()
    let journal = InMemoryVersionLockApplicationReceiptJournal()
    let sessions = try ReportingSessionCacheFixture()
    let unauthorized = AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
    let transport = VersionLockReceiptTransport(responses: [
      .success(unauthorized), .success(acceptsRefreshedSession ? Self.validResponse : unauthorized),
    ])
    let log = VersionLockReceiptLog()
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: sessions, transport: transport, journal: journal,
      identity: try Self.identity(for: key), signingKey: VersionLockReceiptSigningKey(key: key),
      logger: { log.append($0) }
    )

    await reporter.recordAndDeliver(assignment: try Self.assignment(), outcome: .applied, reason: nil)

    #expect(transport.bodies.count == 2, "Expected one version-lock receipt retry after HTTP 401")
    #expect(await sessions.invalidationCount == 1)
    let body = try #require(transport.bodies.first)
    #expect(transport.bodies == [body, body])
    #expect(transport.credentials.first === sessions.initial)
    #expect(transport.credentials.dropFirst().first === sessions.refreshed)
    #expect(log.events == [acceptsRefreshedSession ? .delivered : .refused])
    #expect(try await journal.pending().isEmpty)

    await reporter.flushPending()
    #expect(transport.bodies == [body, body])
    #expect(await sessions.invalidationCount == 1)
  }

  @Test("a permanently refused receipt is not posted on later flushes",
    arguments: [400, 409], [true, false])
  func retiresPermanentRefusal(statusCode: Int, durable: Bool) async throws {
    let key = P256.Signing.PrivateKey()
    let directory = try makeVersionLockReceiptTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal: any VersionLockApplicationReceiptJournal = durable
      ? DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
      : InMemoryVersionLockApplicationReceiptJournal()
    let sessions = try ReportingSessionCacheFixture()
    let transport = VersionLockReceiptTransport(
      response: .success(.init(statusCode: statusCode, retryAfter: nil, body: Data())))
    let identity = try Self.identity(for: key)
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: sessions, transport: transport, journal: journal,
      identity: identity, signingKey: VersionLockReceiptSigningKey(key: key)
    )
    await reporter.recordAndDeliver(assignment: try Self.assignment(), outcome: .applied, reason: nil)
    let refused = try #require(transport.bodies.first)

    let reopened: any VersionLockApplicationReceiptJournal = durable
      ? DarwinVersionLockApplicationReceiptJournal(testDirectory: directory) : journal
    let retry = VersionLockApplicationReceiptReporter(
      sessionAcquirer: sessions, transport: transport, journal: reopened,
      identity: identity, signingKey: VersionLockReceiptSigningKey(key: key)
    )
    await retry.flushPending()

    #expect(transport.bodies == [refused], "A permanently refused receipt must not be resent")
    #expect(try await reopened.pending().isEmpty)
    #expect(await sessions.invalidationCount == 0)
  }

  @Test("a receipt from a different authority version never uses the current reporter's session",
    arguments: [true, false])
  func flushChecksAuthorityBeforeSending(superseded: Bool) async throws {
    let key = P256.Signing.PrivateKey()
    let directory = try makeVersionLockReceiptTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
    let writer = VersionLockApplicationReceiptReporter(
      sessionAcquirer: VersionLockReceiptSessionAcquirer(),
      transport: VersionLockReceiptTransport(
        response: .success(.init(statusCode: 503, retryAfter: nil, body: Data()))),
      journal: journal, identity: try Self.identity(for: key, authorityVersion: 2),
      signingKey: VersionLockReceiptSigningKey(key: key)
    )
    await writer.recordAndDeliver(assignment: try Self.assignment(), outcome: .applied, reason: nil)
    let persisted = try #require(journal.pending().first)

    let sessions = try ReportingSessionCacheFixture()
    let transport = VersionLockReceiptTransport(
      response: .success(.init(statusCode: 401, retryAfter: nil, body: Data())))
    let reopened = DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: sessions, transport: transport, journal: reopened,
      identity: try Self.identity(for: key, authorityVersion: superseded ? 3 : 1),
      signingKey: VersionLockReceiptSigningKey(key: key)
    )
    await reporter.flushPending()
    await reporter.flushPending()

    #expect(transport.bodies.isEmpty, "A different authority must not post the receipt")
    #expect(await sessions.acquisitionCount == 0)
    #expect(await sessions.invalidationCount == 0)
    let pending = try DarwinVersionLockApplicationReceiptJournal(testDirectory: directory).pending()
    #expect(pending == (superseded ? [] : [persisted]))
  }

  @Test("a rotated signing authority replaces an undelivered semantic receipt")
  func rotatedAuthorityReplacesPendingReceipt() async throws {
    let oldKey = P256.Signing.PrivateKey()
    let currentKey = P256.Signing.PrivateKey()
    let directory = try makeVersionLockReceiptTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
    let oldReporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: VersionLockReceiptSessionAcquirer(),
      transport: VersionLockReceiptTransport(
        response: .success(.init(statusCode: 503, retryAfter: nil, body: Data()))),
      journal: journal, identity: try Self.identity(for: oldKey),
      signingKey: VersionLockReceiptSigningKey(key: oldKey),
      receiptID: { "30000000-0000-4000-8000-800000000002" }
    )
    await oldReporter.recordAndDeliver(
      assignment: try Self.assignment(), outcome: .applied, reason: nil
    )
    #expect(try journal.pending().count == 1)

    let delivered = VersionLockReceiptTransport(response: .success(Self.validResponse))
    let currentReporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: VersionLockReceiptSessionAcquirer(), transport: delivered,
      journal: journal,
      identity: try Self.identity(
        for: currentKey, keyID: "40000000-0000-4000-8000-000000000002",
        authorityVersion: 3),
      signingKey: VersionLockReceiptSigningKey(key: currentKey),
      receiptID: { "30000000-0000-4000-8000-800000000003" }
    )
    await currentReporter.recordAndDeliver(
      assignment: try Self.assignment(), outcome: .applied, reason: nil
    )

    let receipt = try VersionLockProtocolV1.decodeReceipt(try #require(delivered.bodies.first))
    #expect(receipt.deviceKeyId == "40000000-0000-4000-8000-000000000002")
    #expect(receipt.deviceAuthorityVersion == 3)
    #expect(try journal.pending().isEmpty)
  }

  @Test("signing failure before durable enqueue is observable")
  func signingFailureIsLogged() async throws {
    let key = P256.Signing.PrivateKey()
    let journal = InMemoryVersionLockApplicationReceiptJournal()
    let log = VersionLockReceiptLog()
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: VersionLockReceiptSessionAcquirer(),
      transport: VersionLockReceiptTransport(response: .success(Self.validResponse)),
      journal: journal, identity: try Self.identity(for: key),
      signingKey: FailingVersionLockReceiptSigningKey(),
      logger: { event in log.append(event) }
    )

    await reporter.recordAndDeliver(
      assignment: try Self.assignment(), outcome: .applied, reason: nil)

    #expect(log.events == [.failed])
    #expect(try await journal.pending().isEmpty)
  }

  @Test("post-rename directory sync failure is surfaced and leaves the retry record visible")
  func postRenameDirectorySyncFailureIsObservable() async throws {
    let key = P256.Signing.PrivateKey()
    let directory = try makeVersionLockReceiptTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let synchronizer = VersionLockReceiptSynchronizer(failAt: 3)
    let journal = DarwinVersionLockApplicationReceiptJournal(
      testDirectory: directory, synchronize: { descriptor in synchronizer.synchronize(descriptor) }
    )
    let log = VersionLockReceiptLog()
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: VersionLockReceiptSessionAcquirer(),
      transport: VersionLockReceiptTransport(response: .success(Self.validResponse)),
      journal: journal, identity: try Self.identity(for: key),
      signingKey: VersionLockReceiptSigningKey(key: key),
      logger: { event in log.append(event) }
    )

    await reporter.recordAndDeliver(
      assignment: try Self.assignment(), outcome: .applied, reason: nil)

    #expect(synchronizer.calls == 3)
    #expect(log.events == [.failed])
    #expect(
      try DarwinVersionLockApplicationReceiptJournal(testDirectory: directory).pending().count == 1)
  }

  @Test("the durable journal retains only the newest delivered application keys")
  func deliveredReceiptRetentionIsBounded() throws {
    let directory = try makeVersionLockReceiptTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
    var receipts: [Data] = []
    for index in 0...32 {
      let receipt = try Self.receipt(index: index)
      receipts.append(receipt)
      #expect(try journal.enqueue(receipt) == receipt)
      try journal.markDelivered(
        receiptID: "30000000-0000-4000-8000-\(String(format: "%012d", index + 1))")
    }

    let restarted = DarwinVersionLockApplicationReceiptJournal(testDirectory: directory)
    #expect(try restarted.enqueue(try #require(receipts.last)) == nil)
    #expect(try restarted.enqueue(try #require(receipts.first)) == receipts.first)
  }

  private static let date = Date(timeIntervalSince1970: 1_788_174_001.125)
  private static let validResponse = AgentHTTPResponse(
    statusCode: 200, retryAfter: nil,
    body: Data(#"{"status":"committed","receivedAt":"2026-09-06T12:00:00Z"}"#.utf8),
    contentType: "application/json", contentEncoding: nil, cacheControl: "no-store"
  )

  private static func assignment() throws -> VersionLockAssignmentV1 {
    let document =
      #"{"schemaId":"urn:brewmdm:protocol:version-lock-assignment:v1","schemaVersion":1,"semantic":"advisory-desired-state","#
      + #""requiredConsumerCapability":"version-locking-visibility/v1","effectiveRevision":7,"#
      + #""manifestDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","#
      + #""snapshotId":"snapshot-1","issuedAt":"2026-09-06T12:00:00Z"}"#
    return try JSONDecoder().decode(
      VersionLockAssignmentV1.self,
      from: Data(document.utf8))
  }

  private static func receipt(index: Int) throws -> Data {
    let value = VersionLockApplicationReceiptV1(
      instanceId: "10000000-0000-4000-8000-000000000001",
      deviceId: "20000000-0000-4000-8000-000000000001",
      deviceKeyId: "40000000-0000-4000-8000-000000000001",
      deviceKeyFingerprint: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(repeating: 1, count: 32)),
      deviceAuthorityVersion: 2,
      receiptId: "30000000-0000-4000-8000-\(String(format: "%012d", index + 1))",
      effectiveRevision: UInt64(index + 1),
      manifestDigest: String(repeating: "a", count: 64), outcome: .applied,
      occurredAt: "2026-09-06T12:00:00Z",
      signature: .init(value: VersionLockReceiptIdentity.placeholderSignature)
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }

  private static func identity(
    for key: P256.Signing.PrivateKey,
    keyID: String = "40000000-0000-4000-8000-000000000001",
    authorityVersion: UInt64 = 2
  ) throws -> VersionLockReceiptIdentity {
    try .init(
      instanceID: "10000000-0000-4000-8000-000000000001",
      deviceID: "20000000-0000-4000-8000-000000000001",
      keyID: keyID,
      keyFingerprint: Data(SHA256.hash(data: key.publicKey.x963Representation)),
      deviceAuthorityVersion: authorityVersion
    )
  }
}

private struct VersionLockReceiptSessionAcquirer: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential { try .init(bytes: Data(0..<32)) }
}

private final class VersionLockReceiptTransport: VersionLockApplicationReceiptTransport,
  @unchecked Sendable
{
  private let responses: [Result<AgentHTTPResponse, AgentHTTPTransportError>]
  private let lock = NSLock()
  private var stored: [(body: Data, credential: DeviceSessionCredential)] = []
  init(response: Result<AgentHTTPResponse, AgentHTTPTransportError>) { responses = [response] }
  init(responses: [Result<AgentHTTPResponse, AgentHTTPTransportError>]) { self.responses = responses }
  var bodies: [Data] { lock.withLock { stored.map { $0.body } } }
  var credentials: [DeviceSessionCredential] { lock.withLock { stored.map { $0.credential } } }
  func versionLockApplicationReceipt(body: Data, credential: DeviceSessionCredential) throws
    -> AgentHTTPResponse
  {
    try lock.withLock {
      stored.append((body, credential))
      return try responses[min(stored.count, responses.count) - 1].get()
    }
  }
}

private struct VersionLockReceiptSigningKey: DeviceIdentitySigningKey {
  let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
  let key: P256.Signing.PrivateKey
  var returnsHighS = false
  func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
  func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
    #expect(purpose == .versionLockApplicationReceiptV1)
    let signature = try key.signature(for: message).rawRepresentation
    guard returnsHighS else { return signature }
    let order = Data([
      0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
      0xff, 0xbc, 0xe6, 0xfa, 0xad, 0xa7, 0x17, 0x9e, 0x84, 0xf3, 0xb9, 0xca, 0xc2, 0xfc, 0x63,
      0x25, 0x51,
    ])
    return signature.prefix(32)
      + VersionLockApplicationReceiptReporter.subtract(order, signature.suffix(32))
  }
}

private struct FailingVersionLockReceiptSigningKey: DeviceIdentitySigningKey {
  let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
  func publicKeyX963() async throws -> Data { throw DeviceIdentityError.signingFailed }
  func sign(_: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
    throw DeviceIdentityError.signingFailed
  }
}

private final class VersionLockReceiptLog: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [VersionLockApplicationReceiptDeliveryLogEvent] = []
  func append(_ event: VersionLockApplicationReceiptDeliveryLogEvent) {
    lock.withLock { values.append(event) }
  }
  var events: [VersionLockApplicationReceiptDeliveryLogEvent] { lock.withLock { values } }
}

private final class VersionLockReceiptSynchronizer: @unchecked Sendable {
  private let lock = NSLock()
  private let failAt: Int
  private var count = 0
  init(failAt: Int) { self.failAt = failAt }
  func synchronize(_: Int32) -> Int32 {
    lock.withLock {
      count += 1
      return count == failAt ? -1 : 0
    }
  }
  var calls: Int { lock.withLock { count } }
}

private func makeVersionLockReceiptTestDirectory() throws -> URL {
  let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    .appendingPathComponent("brewmdm-version-lock-receipt-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(
    at: directory, withIntermediateDirectories: false,
    attributes: [.posixPermissions: 0o700])
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
  guard chown(directory.path, geteuid(), getegid()) == 0, chmod(directory.path, S_IRWXU) == 0 else {
    throw AgentHTTPTransportError.transportFailed
  }
  return directory
}
