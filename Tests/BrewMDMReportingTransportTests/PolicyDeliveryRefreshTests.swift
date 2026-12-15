import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite(.serialized)
struct PolicyDeliveryRefreshTests {
  @Test func unchangedRedeliveryReportsDistinctDelivery() async throws {
    let fixture = try PolicyDeliveryFixture.load()
    let directory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = InMemoryPolicyTrustStore()
    let transport = try Self.transport()
    PolicyDeliveryURLProtocol.plan([
      .bootstrap(fixture.bootstrap),
      .effective(fixture.policy, field: fixture.firstDelivery),
      .receipt("committed"),
      .effective(fixture.policy, field: fixture.currentDelivery),
      .failure(status: 503, body: Self.unavailable),
      .lostResponse(path: ackPath),
      .receipt("replayed"),
      .effective(fixture.policy, field: fixture.currentDelivery),
    ])
    defer { PolicyDeliveryURLProtocol.reset() }

    let firstJournal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let first = Self.client(store: store, transport: transport, journal: firstJournal, id: Self.firstAck)
    #expect(try await first.refresh(authority: fixture.authority) == .accepted)
    let trust = try #require(await store.encodedRecordForTesting())
    let second = Self.client(store: store, transport: transport, journal: firstJournal, id: Self.currentAck)
    #expect(try await second.refresh(authority: fixture.authority) == .idempotent)
    #expect(await store.encodedRecordForTesting() == trust)

    let initialPosts = PolicyDeliveryURLProtocol.posts
    // Red on base: both refreshes verified, but old outcome dedup suppressed redelivery.
    #expect(initialPosts.map(\.delivery) == [fixture.firstDelivery, fixture.currentDelivery])
    try #require(initialPosts.count == 2)
    let expected = try fixture.expectedPosts()
    #expect(initialPosts.map(\.body) == expected.map(\.body))
    #expect(initialPosts.allSatisfy { $0.contentType == "application/json" && !$0.hasIdempotencyKey })
    #expect(try firstJournal.pending().count == 1)

    let restarted = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let newCredential = DeliverySessions(replacement: true)
    let reporter = Self.reporter(transport, restarted, id: Self.unusedAck, sessions: newCredential)
    await reporter.flushPending()
    #expect(try restarted.pending().count == 1)
    await reporter.flushPending()
    #expect(try restarted.pending().isEmpty)
    let duplicate = Self.client(store: store, transport: transport, journal: restarted, id: Self.unusedAck)
    #expect(try await duplicate.refresh(authority: fixture.authority) == .idempotent)
    #expect(await store.encodedRecordForTesting() == trust)
    let posts = PolicyDeliveryURLProtocol.posts
    #expect(posts.map(\.body) == [expected[0].body, expected[1].body, expected[1].body, expected[1].body])
    #expect(posts.map(\.delivery) == [fixture.firstDelivery, fixture.currentDelivery, fixture.currentDelivery, fixture.currentDelivery])
    #expect(posts.map(\.usesReplacementCredential) == [false, false, true, true])
    #expect(PolicyDeliveryURLProtocol.requests.filter { $0.path != ackPath }.allSatisfy { $0.delivery == nil })
    #expect(PolicyDeliveryURLProtocol.remaining == 0)
    try fixture.exportPairedPostsIfRequested(posts.prefix(2))
  }

  /// The Go signer's committed transcript: bootstrap and signed policy exactly as the control plane served them.
  /// The agent verifies the policy against that bootstrap alone, then acknowledges the unchanged bytes for the
  /// second delivery ID. Its two POST bodies are the committed vector the control plane replays.
  @Test func committedGoTranscriptRedeliveryMatchesCommittedVector() async throws {
    let fixture = try PolicyDeliveryFixture.committedGoTranscript()
    let directory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = InMemoryPolicyTrustStore()
    let transport = try Self.transport()
    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    PolicyDeliveryURLProtocol.plan([
      .bootstrap(fixture.bootstrap),
      .effective(fixture.policy, field: fixture.firstDelivery),
      .receipt("committed"),
      .effective(fixture.policy, field: fixture.currentDelivery),
      .receipt("committed"),
    ])
    defer { PolicyDeliveryURLProtocol.reset() }

    let first = Self.client(store: store, transport: transport, journal: journal, id: Self.firstAck)
    #expect(try await first.refresh(authority: fixture.authority) == .accepted)
    let trust = try #require(await store.encodedRecordForTesting())
    let second = Self.client(store: store, transport: transport, journal: journal, id: Self.currentAck)
    #expect(try await second.refresh(authority: fixture.authority) == .idempotent)
    #expect(await store.encodedRecordForTesting() == trust)

    let posts = PolicyDeliveryURLProtocol.posts
    #expect(posts.map(\.delivery) == [fixture.firstDelivery, fixture.currentDelivery])
    #expect(posts.allSatisfy { $0.contentType == "application/json" && !$0.hasIdempotencyKey })
    #expect(try journal.pending().isEmpty)
    #expect(PolicyDeliveryURLProtocol.remaining == 0)
    try fixture.exportPairedPostsIfRequested(posts.prefix(2))
    let actual = posts.map { PolicyDeliveryFixture.PairedPost(deliveryId: $0.delivery ?? "", body: $0.body) }
    let expected = try fixture.expectedPosts()
    #expect(actual == expected)
    #expect(actual == (try PolicyDeliveryFixture.committedVector()))
  }

  @Test func v9AcknowledgesThePersistedRevisionOnBothDeliveryPaths() async throws {
    let instanceId = "60000000-0000-4000-8000-000000000001"
    let deviceId = "60000000-0000-4000-8000-000000000002"
    let key = P256.Signing.PrivateKey()
    let publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
    let pinned = PolicyPinnedTrustV2(
      instanceId: instanceId, deviceId: deviceId, policyKeyEpoch: 4, policyRootPublicKey: publicKey,
      policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
    )
    let store = InMemoryPolicyTrustStore()
    let trustOnly = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: pinned)
    try await store.transaction { _ in .replace(trustOnly, ()) }
    let authority = PolicyBootstrapAuthority(
      instanceId: instanceId, deviceId: deviceId, activeDeviceKeyFingerprint: pinned.policyRootFingerprint,
      deviceAuthorityVersion: 1, canonicalOrigin: "https://control.example", expectedPolicyKeyEpoch: 4
    )
    let rules = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
    let payload = EffectivePolicyPayloadV9(formulae: rules, casks: rules, localHomebrewWrites: .deny)
    let canonical = try EffectivePolicyProtocolV9.canonicalEffectivePolicyPayloadV9(payload)
    let capabilities: Set<String> = ["local-homebrew-writes-reader/v1"]
    var envelope = EffectivePolicyEnvelopeV9(
      instanceId: instanceId, deviceId: deviceId, baselineRevision: 3, effectiveRevision: 5, signingKeyEpoch: 4,
      issuedAt: 1_800_000_000, payload: payload,
      canonicalPayloadSha256: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: canonical))),
      canonicalPayloadLength: UInt64(canonical.count)
    )
    let signed = try EffectivePolicyProtocolV9.buildEffectivePolicySignedBytesV9(envelope, capabilities: capabilities)
    let signature = try key.signature(for: signed)
    envelope.signatures = [.init(epoch: 4, signature: try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
      DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(signature.rawRepresentation)
    ))]
    let body = try EffectivePolicyProtocolV9.encodeEffectivePolicyV9(envelope, capabilities: capabilities)
    let directory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let transport = try Self.transport()
    let delivery = "60000000-0000-4000-8000-000000000003"
    PolicyDeliveryURLProtocol.plan([
      .effective(body, field: nil), .receipt("committed"),
      .effective(body, field: delivery), .receipt("committed"),
    ])
    defer { PolicyDeliveryURLProtocol.reset() }

    let first = Self.client(store: store, transport: transport, journal: journal, id: Self.firstAck)
    #expect(try await first.refresh(authority: authority) == .accepted)
    #expect(try await PolicyTrustManager(store: store).enforcementContext(authority: authority).effectiveRevision == 5)
    let second = Self.client(store: store, transport: transport, journal: journal, id: Self.currentAck)
    #expect(try await second.refresh(authority: authority) == .idempotent)
    let posts = PolicyDeliveryURLProtocol.posts
    #expect(posts.map(\.delivery) == [nil, delivery])
    for posted in posts {
      let report = try PolicyApplicationAcknowledgementProtocolV1.decode(posted.body)
      #expect(report.outcome == .applied && report.effectiveRevision == 5)
    }
    #expect(PolicyDeliveryURLProtocol.remaining == 0)
  }

  @Test func malformedMetadataDoesNotStopVerifiedApplication() async throws {
    let fixture = try PolicyDeliveryFixture.local()
    var tampered = try EffectivePolicyProtocolV2.decodeEffectivePolicyEnvelope(from: fixture.policy)
    // Another valid signature encoding from the public vector, for a different message.
    tampered.signatures[0].signature = try EffectivePolicyProtocolV2.decodeBootstrap(from: fixture.bootstrap).signature
    let tamperedBytes = try JSONEncoder().encode(tampered)
    let directory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transport = try Self.transport()
    let store = InMemoryPolicyTrustStore()
    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let client = Self.client(store: store, transport: transport, journal: journal, id: Self.firstAck)
    let malformed = "\(fixture.firstDelivery), \(fixture.firstDelivery)"
    PolicyDeliveryURLProtocol.plan([
      .bootstrap(fixture.bootstrap),
      .effective(fixture.policy, field: malformed),
      .effective(tamperedBytes, field: malformed),
      .effective(tamperedBytes, field: fixture.firstDelivery),
      .receipt("committed"),
    ])
    defer { PolicyDeliveryURLProtocol.reset() }

    #expect(try await client.refresh(authority: fixture.authority) == .accepted)
    let trust = try #require(await store.encodedRecordForTesting())
    #expect(PolicyDeliveryURLProtocol.posts.isEmpty)
    #expect(try journal.pending().isEmpty)
    await #expect(throws: PolicyRefreshError.responseRejected) {
      _ = try await client.refresh(authority: fixture.authority)
    }
    #expect(PolicyDeliveryURLProtocol.posts.isEmpty)
    await #expect(throws: PolicyRefreshError.responseRejected) {
      _ = try await client.refresh(authority: fixture.authority)
    }
    let refusal = try #require(PolicyDeliveryURLProtocol.posts.first)
    #expect(refusal.delivery == nil)
    let report = try PolicyApplicationAcknowledgementProtocolV1.decode(refusal.body)
    #expect(report.outcome == .refused && report.effectiveRevision == fixture.revision)
    #expect(await store.encodedRecordForTesting() == trust)
    #expect(PolicyDeliveryURLProtocol.remaining == 0)
  }

  @Test func unauthorizedFetchCannotSupplyDeliveryID() async throws {
    let fixture = try PolicyDeliveryFixture.local()
    let directory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transport = try Self.transport()
    let sessions = DeliverySessions()
    let client = Self.client(store: InMemoryPolicyTrustStore(), transport: transport,
                             journal: DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory),
                             id: Self.currentAck, sessions: sessions)
    PolicyDeliveryURLProtocol.plan([
      .bootstrap(fixture.bootstrap),
      .effective(Data(), field: fixture.firstDelivery, status: 401),
      .effective(fixture.policy, field: fixture.currentDelivery),
      .receipt("committed"),
      .init(path: "/agent/v1/setup-progress", status: 200,
            headers: [deliveryField: fixture.firstDelivery], body: Data()),
    ])
    defer { PolicyDeliveryURLProtocol.reset() }

    #expect(try await client.refresh(authority: fixture.authority) == .accepted)
    #expect(await sessions.invalidations == 1)
    #expect(PolicyDeliveryURLProtocol.posts.map(\.delivery) == [fixture.currentDelivery])
    #expect(try PolicyDeliveryURLProtocol.posts.map(\.body) == [fixture.expectedPosts()[1].body])
    #expect(PolicyDeliveryURLProtocol.requests.filter { $0.path == effectivePath }.map(\.usesReplacementCredential) == [false, true])
    let credential = try await sessions.acquireSession()
    let unrelated = try await transport.setupProgress(credential: credential)
    #expect(unrelated.statusCode == 200)
    #expect(unrelated.policyDelivery == .absent)
    #expect(PolicyDeliveryURLProtocol.requests.filter { $0.path != ackPath }.allSatisfy { $0.delivery == nil })
    #expect(PolicyDeliveryURLProtocol.remaining == 0)
  }

  @Test func staleRetiresOnlyExplicitPendingOutcome() async throws {
    let fixture = try PolicyDeliveryFixture.local()
    let directory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = InMemoryPolicyTrustStore()
    let transport = try Self.transport()
    let journal = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let first = Self.client(store: store, transport: transport, journal: journal, id: Self.firstAck)
    let legacy = Self.client(store: store, transport: transport, journal: journal, id: Self.unusedAck)
    let busy = PolicyDeliveryURLProtocol.Step.failure(status: 503, body: Self.unavailable)
    let stale = PolicyDeliveryURLProtocol.Step.failure(status: 409, body: Self.stale)
    PolicyDeliveryURLProtocol.plan([
      .bootstrap(fixture.bootstrap), .effective(fixture.policy, field: fixture.firstDelivery), busy,
      .effective(fixture.policy, field: nil), stale,
    ])
    defer { PolicyDeliveryURLProtocol.reset() }

    #expect(try await first.refresh(authority: fixture.authority) == .accepted)
    let trust = try #require(await store.encodedRecordForTesting())
    #expect(try await legacy.refresh(authority: fixture.authority) == .idempotent)
    let pending = try journal.pending()
    #expect(pending.map(\.acknowledgement.acknowledgementId) == [Self.firstAck, Self.unusedAck])
    #expect(pending.map { $0.deliveryID?.wireValue } == [fixture.firstDelivery, nil])
    #expect(PolicyDeliveryURLProtocol.remaining == 0)

    let restarted = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let reporter = Self.reporter(transport, restarted, id: Self.currentAck, sessions: DeliverySessions())
    let nonterminal: [PolicyDeliveryURLProtocol.Step] = [
      .failure(status: 409, body: #"{"error":"policy-acknowledgement-conflict","retryable":false,"cause":"fixture","requestId":"fixture"}"#),
      .failure(status: 409, body: Self.stale.replacingOccurrences(of: "false", with: "true")),
      .failure(status: 409, body: Self.stale.replacingOccurrences(of: "false", with: #""false""#)),
      .failure(status: 409, body: Self.stale.replacingOccurrences(of: "false", with: "0")),
      .failure(status: 409, body: #"{"error":"policy-delivery-not-current","retryable":false}"#),
      .failure(status: 409, body: String(Self.stale.dropLast()) + #", "retryable":false}"#),
      .failure(status: 409, body: String(Self.stale.dropLast()) + ",}"),
      .failure(status: 409, body: Self.stale, headers: ["Content-Type": "text/plain", "Cache-Control": "no-store"]),
      .failure(status: 409, body: Self.stale, headers: ["Content-Type": "application/json"]),
      .failure(status: 401, body: Self.stale),
      .failure(status: 200, body: Self.stale),
      busy,
    ]
    let originalPosts = PolicyDeliveryURLProtocol.posts
    try #require(originalPosts.count == 2)
    for (index, response) in (nonterminal + [stale]).enumerated() {
      PolicyDeliveryURLProtocol.plan([response, busy])
      await reporter.flushPending()
      #expect(PolicyDeliveryURLProtocol.posts.suffix(2).map(\.body) == originalPosts.map(\.body))
      #expect(PolicyDeliveryURLProtocol.posts.suffix(2).map(\.delivery) == [fixture.firstDelivery, nil])
      #expect(PolicyDeliveryURLProtocol.remaining == 0)
      let expectedPending = index == nonterminal.count ? Array(pending.suffix(1)) : pending
      #expect(try restarted.pending() == expectedPending, "retirement matrix case \(index)")
    }

    let current = Self.client(store: store, transport: transport, journal: restarted, id: Self.currentAck)
    PolicyDeliveryURLProtocol.plan([.effective(fixture.policy, field: fixture.currentDelivery), .receipt("committed"), busy])
    #expect(try await current.refresh(authority: fixture.authority) == .idempotent)
    let newPost = try #require(PolicyDeliveryURLProtocol.posts.last)
    #expect(newPost.delivery == fixture.currentDelivery)
    #expect(try newPost.body == fixture.expectedPosts()[1].body)
    await reporter.flushPending()
    #expect(PolicyDeliveryURLProtocol.posts.last?.body == originalPosts[1].body)
    #expect(PolicyDeliveryURLProtocol.posts.last?.delivery == nil)
    #expect(try restarted.pending() == Array(pending.suffix(1)))
    #expect(await store.encodedRecordForTesting() == trust)
    #expect(PolicyDeliveryURLProtocol.remaining == 0)
  }

  fileprivate static let firstAck = "123e4567-e89b-42d3-a456-426614174099"
  fileprivate static let currentAck = "123e4567-e89b-42d3-a456-426614174098"
  private static let unusedAck = "123e4567-e89b-42d3-a456-426614174097"
  private static let unavailable = #"{"error":"unavailable","cause":"A required service is unavailable.","retryable":true,"requestId":"fixture"}"#
  private static let stale = #"{"error":"policy-delivery-not-current","cause":"The request conflicts with current state.","retryable":false,"requestId":"fixture"}"#
  fileprivate static let clock = Date(timeIntervalSince1970: 1_785_753_600)

  private static func transport() throws -> URLSessionAgentHTTPTransport {
    try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://delivery-fixture.example")),
      protocolClasses: [PolicyDeliveryURLProtocol.self]
    )
  }

  private static func client(
    store: InMemoryPolicyTrustStore, transport: URLSessionAgentHTTPTransport,
    journal: DarwinPolicyApplicationAcknowledgementJournal, id: String,
    sessions: DeliverySessions = DeliverySessions()
  ) -> PolicyRefreshClient<InMemoryPolicyTrustStore> {
    PolicyRefreshClient(
      sessionAcquirer: sessions, transport: transport, store: store,
      acknowledgementReporter: reporter(transport, journal, id: id, sessions: sessions)
    )
  }

  private static func reporter(
    _ transport: URLSessionAgentHTTPTransport, _ journal: DarwinPolicyApplicationAcknowledgementJournal,
    id: String, sessions: DeliverySessions
  ) -> PolicyApplicationAcknowledgementReporter {
    PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: sessions, transport: transport, journal: journal,
      now: { clock }, acknowledgementID: { id }, logger: { _ in }
    )
  }
}

private let deliveryField = "BrewMDM-Policy-Delivery-ID"
private let effectivePath = "/agent/v1/policy/effective"
private let bootstrapPath = "/agent/v1/policy/trust-bootstrap"
private let ackPath = "/agent/v1/policy/application-acknowledgements"

private struct PolicyDeliveryFixture {
  let bootstrap: Data
  let policy: Data
  let authority: PolicyBootstrapAuthority
  let revision: UInt64
  let firstDelivery: String
  let currentDelivery: String
  let output: String?

  private static let outputVariable = "BREWMDM_TEST_POLICY_DELIVERY_OUTPUT"
  /// SHA-256 of Fixtures/policy-redelivery-pair/go-delivery.json, the control plane's committed transcript.
  private static let goTranscriptSHA256 = "8a11d3383ec544eb10874f3877448e5013182e8053292d30caf12a076601c792"

  private static var fixtureDirectory: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/policy-redelivery-pair")
  }

  static func load() throws -> Self {
    let environment = ProcessInfo.processInfo.environment
    if let location = environment["BREWMDM_TEST_POLICY_DELIVERY_INPUT"] {
      // Opt-in hosted pairing. Failure to load a requested artifact is a test failure, not a skip.
      return try paired(at: URL(fileURLWithPath: location), output: try #require(environment[outputVariable]))
    }
    return try local()
  }

  /// The committed Go transcript, pinned by digest so a regenerated or edited file fails here first.
  static func committedGoTranscript() throws -> Self {
    let url = fixtureDirectory.appendingPathComponent("go-delivery.json")
    let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    try #require(digest == goTranscriptSHA256)
    return try paired(at: url, output: ProcessInfo.processInfo.environment[outputVariable])
  }

  /// The acknowledgement POSTs the agent produced from the committed transcript, for the control plane to replay.
  static func committedVector() throws -> [PairedPost] {
    try JSONDecoder().decode([PairedPost].self, from: Data(contentsOf: fixtureDirectory.appendingPathComponent("mac-acknowledgements.json")))
  }

  private static func paired(at url: URL, output: String?) throws -> Self {
    let input = try JSONDecoder().decode(PairedInput.self, from: Data(contentsOf: url))
    let bootstrap = try EffectivePolicyProtocolV2.decodeBootstrap(from: input.bootstrap)
    try #require(input.firstDeliveryId != input.currentDeliveryId)
    try #require(bootstrap.policyRootFingerprint == input.authority.policyRootFingerprint)
    return Self(
      bootstrap: input.bootstrap, policy: input.policy, authority: input.authority.authority,
      revision: input.effectiveRevision, firstDelivery: input.firstDeliveryId,
      currentDelivery: input.currentDeliveryId, output: output
    )
  }

  static func local() throws -> Self {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let protocolRoot = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
      .map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent(".build/checkouts/brewmdm-protocol")
    let data = try Data(contentsOf: protocolRoot.appendingPathComponent("vectors/valid/effective-policy-v2.json"))
    let vector = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let bootstrap = try JSONSerialization.data(withJSONObject: #require(vector["bootstrap"]), options: [.sortedKeys])
    let policy = try JSONSerialization.data(withJSONObject: #require(vector["bundle"]), options: [.sortedKeys])
    let signedTrust = try EffectivePolicyProtocolV2.decodeBootstrap(from: bootstrap)
    let pinnedRoot = try #require(vector["rootFingerprint"] as? String)
    try #require(signedTrust.policyRootFingerprint == pinnedRoot)
    return Self(
      bootstrap: bootstrap, policy: policy,
      authority: PolicyBootstrapAuthority(
        instanceId: try #require(vector["instanceId"] as? String), deviceId: try #require(vector["deviceId"] as? String),
        activeDeviceKeyFingerprint: signedTrust.deviceKeyFingerprint, deviceAuthorityVersion: signedTrust.deviceAuthorityVersion,
        canonicalOrigin: signedTrust.canonicalOrigin, expectedPolicyKeyEpoch: signedTrust.policyKeyEpoch
      ),
      revision: try EffectivePolicyProtocolV2.decodeEffectivePolicyEnvelope(from: policy).effectiveRevision,
      firstDelivery: "b0000000-0000-4000-8000-000000000001",
      currentDelivery: "b0000000-0000-4000-8000-000000000002", output: nil
    )
  }

  func expectedPosts() throws -> [PairedPost] {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try zip(
      [firstDelivery, currentDelivery], [PolicyDeliveryRefreshTests.firstAck, PolicyDeliveryRefreshTests.currentAck]
    ).map { delivery, acknowledgement in
      PairedPost(deliveryId: delivery, body: try encoder.encode(PolicyApplicationAcknowledgementV1(
        acknowledgementId: acknowledgement, effectiveRevision: revision,
        outcome: .applied, reason: nil, occurredAt: "2026-08-03T10:40:00.000Z"
      )))
    }
  }

  func exportPairedPostsIfRequested(_ posts: ArraySlice<DeliveryRequest>) throws {
    guard let output else { return }
    let transcript = try posts.map { post in
      PairedPost(deliveryId: try #require(post.delivery), body: post.body)
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(transcript).write(to: URL(fileURLWithPath: output), options: .atomic)
  }

  private struct PairedInput: Decodable {
    let bootstrap: Data
    let policy: Data
    let authority: PairingAuthority
    let effectiveRevision: UInt64
    let firstDeliveryId: String
    let currentDeliveryId: String
  }

  private struct PairingAuthority: Decodable {
    let instanceId: String
    let deviceId: String
    let activeDeviceKeyFingerprint: String
    let deviceAuthorityVersion: UInt64
    let canonicalOrigin: String
    let expectedPolicyKeyEpoch: UInt64
    let policyRootFingerprint: String

    var authority: PolicyBootstrapAuthority {
      PolicyBootstrapAuthority(
        instanceId: instanceId, deviceId: deviceId, activeDeviceKeyFingerprint: activeDeviceKeyFingerprint,
        deviceAuthorityVersion: deviceAuthorityVersion, canonicalOrigin: canonicalOrigin,
        expectedPolicyKeyEpoch: expectedPolicyKeyEpoch
      )
    }
  }

  struct PairedPost: Codable, Equatable {
    let deliveryId: String
    let body: Data
  }
}

private actor DeliverySessions: DeviceSessionAcquiring {
  private(set) var invalidations = 0
  private var replacement: Bool

  init(replacement: Bool = false) { self.replacement = replacement }

  func acquireSession() throws -> DeviceSessionCredential {
    try DeviceSessionCredential(bytes: Data(repeating: replacement ? 0x66 : 0x55, count: 32))
  }

  func invalidateSession(rejectedCredential _: DeviceSessionCredential) {
    invalidations += 1
    replacement = true
  }
}

private struct DeliveryRequest: Sendable {
  let path: String
  let method: String?
  let delivery: String?
  let contentType: String?
  let hasIdempotencyKey: Bool
  let usesReplacementCredential: Bool
  let body: Data

  init(_ request: URLRequest) {
    path = request.url?.path ?? ""
    method = request.httpMethod
    delivery = request.value(forHTTPHeaderField: deliveryField)
    contentType = request.value(forHTTPHeaderField: "Content-Type")
    hasIdempotencyKey = request.value(forHTTPHeaderField: "Idempotency-Key") != nil
    let replacement = Data(repeating: 0x66, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
    usesReplacementCredential = request.value(forHTTPHeaderField: "Authorization") == "Bearer \(replacement)"
    if let bytes = request.httpBody {
      body = bytes
    } else if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var bytes = Data()
      var buffer = [UInt8](repeating: 0, count: 1024)
      while bytes.count <= Int(PolicyApplicationAcknowledgementLimitsV1.outerIngressBytes) {
        let size = stream.read(&buffer, maxLength: buffer.count)
        guard size > 0 else { break }
        bytes.append(contentsOf: buffer.prefix(size))
      }
      body = bytes
    } else {
      body = Data()
    }
  }
}

private final class PolicyDeliveryURLProtocol: URLProtocol {
  struct Step: Sendable {
    let path: String
    let status: Int
    let headers: [String: String]
    let body: Data?

    static func bootstrap(_ body: Data) -> Self {
      var headers = jsonHeaders
      headers[deliveryField] = "unsolicited"
      return .init(path: bootstrapPath, status: 200, headers: headers, body: body)
    }

    static func effective(_ body: Data, field: String?, status: Int = 200) -> Self {
      var headers = jsonHeaders
      headers["brewmdm-policy-delivery-id"] = field
      return .init(path: effectivePath, status: status, headers: headers, body: body)
    }

    static func receipt(_ status: String) -> Self {
      .init(path: ackPath, status: 200, headers: jsonHeaders,
            body: Data(#"{"status":"\#(status)","receivedAt":"2026-12-06T12:00:00Z"}"#.utf8))
    }

    static func failure(status: Int, body: String, headers: [String: String] = jsonHeaders) -> Self {
      .init(path: ackPath, status: status, headers: headers, body: Data(body.utf8))
    }

    static func lostResponse(path: String) -> Self {
      .init(path: path, status: 0, headers: [:], body: nil)
    }

    static let jsonHeaders = ["Content-Type": "application/json", "Cache-Control": "no-store"]
  }

  private struct State: Sendable {
    var plan: [Step] = []
    var requests: [DeliveryRequest] = []
  }
  private static let state = Mutex(State())

  static var requests: [DeliveryRequest] { state.withLock { $0.requests } }
  static var posts: [DeliveryRequest] { requests.filter { $0.path == ackPath && $0.method == "POST" } }
  static var remaining: Int { state.withLock { $0.plan.count } }

  static func plan(_ steps: [Step]) { state.withLock { $0.plan = steps } }
  static func reset() { state.withLock { $0 = State() } }

  override static func canInit(with request: URLRequest) -> Bool { true }
  override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let captured = DeliveryRequest(request)
    let step: Step? = Self.state.withLock {
      $0.requests.append(captured)
      guard $0.plan.first?.path == captured.path else { return nil }
      return $0.plan.removeFirst()
    }
    guard let step else {
      client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
      return
    }
    guard let body = step.body, let url = request.url, let response = HTTPURLResponse(
      url: url, statusCode: step.status, httpVersion: "HTTP/1.1", headerFields: step.headers
    ) else {
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
