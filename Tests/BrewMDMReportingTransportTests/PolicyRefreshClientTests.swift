import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Policy refresh client")
struct PolicyRefreshClientTests {
  @Test("existing trusted state skips bootstrap and only fetches effective policy")
  func existingStateSkipsBootstrap() async throws {
    let fixture = try PolicyTestFixture()
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(
      fixture.bootstrap,
      authority: fixture.authority
    )
    let sessions = PolicyTestSessions()
    let transport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(fixture.envelope)
      )
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions,
      transport: transport,
      store: store
    )

    let result = try await client.refresh(authority: fixture.authority)

    #expect(result == .accepted)
    #expect(await sessions.count == 1)
    #expect(await transport.requests == ["effective"])
  }

  @Test("absent trust bootstraps from enrollment authority then accepts effective policy")
  func absentStateBootstrapsThenAccepts() async throws {
    let fixture = try PolicyTestFixture()
    let sessions = PolicyTestSessions()
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(fixture.bootstrap)
      ),
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(fixture.envelope)
      )
    )
    let store = InMemoryPolicyTrustStore()
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions,
      transport: transport,
      store: store
    )

    let result = try await client.refresh(authority: fixture.authority)

    #expect(result == .accepted)
    #expect(await sessions.count == 2)
    #expect(await transport.requests == ["bootstrap", "effective"])
    #expect(
      try await PolicyTrustManager(store: store)
        .enforcementContext(authority: fixture.authority).effectiveRevision == 11
    )
  }

  @Test("different-instance trust is replaced only through fresh verified bootstrap")
  func differentInstanceTrustReconcilesThroughBootstrap() async throws {
    let stale = try PolicyTestFixture()
    let fresh = try PolicyTestFixture(
      instanceId: "223e4567-e89b-42d3-a456-426614174000",
      deviceId: "223e4567-e89b-42d3-a456-426614174001"
    )
    let store = InMemoryPolicyTrustStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(stale.bootstrap, authority: stale.authority)
    #expect(try await manager.accept(stale.envelope) == .accepted)
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(fresh.bootstrap)
      ),
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(fresh.envelope)
      )
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(),
      transport: transport,
      store: store
    )

    #expect(try await client.refresh(authority: fresh.authority) == .accepted)

    #expect(await transport.requests == ["bootstrap", "effective"])
    #expect(
      try await manager.enforcementContext(authority: fresh.authority).effectiveRevision == 11
    )
    await #expect(throws: PolicyTrustManagerError.authorityChanged) {
      try await manager.enforcementContext(authority: stale.authority)
    }
  }

  @Test("different-instance bootstrap failure is distinct and preserves old trust bytes")
  func differentInstanceBootstrapFailurePreservesOldState() async throws {
    let stale = try PolicyTestFixture()
    let fresh = try PolicyTestFixture(
      instanceId: "323e4567-e89b-42d3-a456-426614174000",
      deviceId: "323e4567-e89b-42d3-a456-426614174001"
    )
    let store = InMemoryPolicyTrustStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(stale.bootstrap, authority: stale.authority)
    #expect(try await manager.accept(stale.envelope) == .accepted)
    let staleBytes = try #require(await store.encodedRecordForTesting())
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(),
      transport: transport,
      store: store
    )

    await #expect(throws: PolicyRefreshError.authorityChanged) {
      _ = try await client.refresh(authority: fresh.authority)
    }

    #expect(await transport.requests == ["bootstrap"])
    #expect(await store.encodedRecordForTesting() == staleBytes)
  }

  @Test("same-instance new-device refresh requires the exact pinned root")
  func sameInstanceNewDeviceRefreshRequiresPinnedRoot() async throws {
    let stale = try PolicyTestFixture()
    let fresh = try PolicyTestFixture(
      instanceId: stale.instanceId,
      deviceId: "423e4567-e89b-42d3-a456-426614174001",
      rootKey: stale.rootKey
    )
    let store = InMemoryPolicyTrustStore()
    let manager = PolicyTrustManager(store: store)
    try await manager.bootstrap(stale.bootstrap, authority: stale.authority)
    #expect(try await manager.accept(stale.envelope) == .accepted)
    let client = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(),
      transport: PolicyTestTransport(
        bootstrapResponse: AgentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try JSONEncoder().encode(fresh.bootstrap)
        ),
        effectiveResponse: AgentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try JSONEncoder().encode(fresh.envelope)
        )
      ),
      store: store
    )

    #expect(try await client.refresh(authority: fresh.authority) == .accepted)
    #expect(
      try await manager.enforcementContext(authority: fresh.authority).effectiveRevision == 11
    )
  }

  @Test("second session acquisition after bootstrap fails closed without fetching effective policy")
  func secondSessionAcquisitionFailureStopsBeforeEffectivePolicy() async throws {
    let fixture = try PolicyTestFixture()
    let sessions = PolicyTestRetryingSessions(results: [
      .success(try DeviceSessionCredential(bytes: Data(0 ..< 32))),
      .failure(.terminal),
    ])
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(fixture.bootstrap)
      )
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions,
      transport: transport,
      store: InMemoryPolicyTrustStore()
    )

    await #expect(throws: PolicyRefreshError.unavailable) {
      _ = try await client.refresh(authority: fixture.authority)
    }

    #expect(await sessions.count == 2)
    #expect(await transport.requests == ["bootstrap"])
  }

  @Test("corrupt local trust fails closed before session or network acquisition")
  func corruptStateFailsBeforeNetwork() async throws {
    let sessions = PolicyTestSessions()
    let transport = PolicyTestTransport()
    let store = InMemoryPolicyTrustStore(corruptRecordForTesting: Data("corrupt".utf8))
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions,
      transport: transport,
      store: store
    )

    await #expect(throws: PolicyRefreshError.stateUnavailable) {
      _ = try await client.refresh(authority: try PolicyTestFixture().authority)
    }
    #expect(await sessions.count == 0)
    #expect(await transport.requests.isEmpty)
  }

  @Test("malformed bootstrap fails without fetching policy or establishing trust")
  func malformedBootstrapFailsClosed() async throws {
    let fixture = try PolicyTestFixture()
    let sessions = PolicyTestSessions()
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: Data(#"{"unexpected":"secret-policy-material"}"#.utf8)
      )
    )
    let store = InMemoryPolicyTrustStore()
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions,
      transport: transport,
      store: store
    )

    do {
      _ = try await client.refresh(authority: fixture.authority)
      Issue.record("expected bootstrap rejection")
    } catch {
      #expect(error as? PolicyRefreshError == .responseRejected)
      #expect(String(describing: error) == "response-rejected")
      #expect(!String(reflecting: error).contains("secret-policy-material"))
    }
    #expect(await sessions.count == 1)
    #expect(await transport.requests == ["bootstrap"])
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      _ = try await PolicyTrustManager(store: store)
        .enforcementContext(authority: fixture.authority)
    }
  }

  @Test("temporarily unavailable bootstrap preserves the enrollment-session retry path")
  func unavailableBootstrapCanRetry() async throws {
    let fixture = try PolicyTestFixture()
    let sessions = PolicyTestSessions()
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions,
      transport: transport,
      store: InMemoryPolicyTrustStore()
    )

    await #expect(throws: PolicyRefreshError.unavailable) {
      _ = try await client.refresh(authority: fixture.authority)
    }
    #expect(await sessions.count == 1)
    #expect(await transport.requests == ["bootstrap"])
  }

  @Test("missing initial effective policy remains retryable after trust bootstrap")
  func missingInitialEffectivePolicyCanRetry() async throws {
    let fixture = try PolicyTestFixture()
    let sessions = PolicyTestSessions()
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(fixture.bootstrap)
      ),
      effectiveResponse: AgentHTTPResponse(statusCode: 404, retryAfter: nil, body: Data())
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions,
      transport: transport,
      store: InMemoryPolicyTrustStore()
    )

    await #expect(throws: PolicyRefreshError.unavailable) {
      _ = try await client.refresh(authority: fixture.authority)
    }
    #expect(await sessions.count == 2)
    #expect(await transport.requests == ["bootstrap", "effective"])
  }

  @Test("transient trust-store writes remain retryable with the leased session")
  func transientTrustStoreFailuresCanRetry() {
    typealias Client = PolicyRefreshClient<InMemoryPolicyTrustStore>
    #expect(Client.mapManagerError(PolicyTrustManagerError.contention) == .unavailable)
    #expect(Client.mapManagerError(PolicyTrustManagerError.persistenceFailure) == .unavailable)
    #expect(Client.mapManagerError(PolicyTrustManagerError.stateUnavailable) == .stateUnavailable)
    #expect(Client.mapManagerError(PolicyTrustManagerError.authorityChanged) == .authorityChanged)
  }

  @Test("effective policy is verified against pinned trust before last-known-good persistence")
  func effectivePolicyMustVerifyPinnedTrust() async throws {
    let fixture = try PolicyTestFixture()
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(
      fixture.bootstrap,
      authority: fixture.authority
    )
    var substituted = fixture.envelope
    substituted.signatures[0].signature = PolicyTestFixture.placeholderSignature
    let transport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(substituted)
      )
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(),
      transport: transport,
      store: store
    )

    await #expect(throws: PolicyRefreshError.responseRejected) {
      _ = try await client.refresh(authority: fixture.authority)
    }
    #expect(await transport.requests == ["effective"])
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      _ = try await PolicyTrustManager(store: store)
        .enforcementContext(authority: fixture.authority)
    }
  }
}

private actor PolicyTestSessions: DeviceSessionAcquiring {
  private(set) var count = 0

  func acquireSession() throws -> DeviceSessionCredential {
    count += 1
    return try DeviceSessionCredential(bytes: Data(0..<32))
  }
}

private actor PolicyTestRetryingSessions: DeviceSessionAcquiring {
  private var results: [Result<DeviceSessionCredential, DeviceSessionAcquisitionError>]
  private(set) var count = 0

  init(results: [Result<DeviceSessionCredential, DeviceSessionAcquisitionError>]) {
    self.results = results
  }

  func acquireSession() throws -> DeviceSessionCredential {
    count += 1
    return try results.removeFirst().get()
  }
}

private actor PolicyTestTransport: PolicyHTTPTransport {
  private let bootstrapResponse: AgentHTTPResponse?
  private let effectiveResponse: AgentHTTPResponse?
  private(set) var requests: [String] = []

  init(
    bootstrapResponse: AgentHTTPResponse? = nil,
    effectiveResponse: AgentHTTPResponse? = nil
  ) {
    self.bootstrapResponse = bootstrapResponse
    self.effectiveResponse = effectiveResponse
  }

  func policyTrustBootstrap(
    credential: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    requests.append("bootstrap")
    guard let bootstrapResponse else { throw AgentHTTPTransportError.transportFailed }
    return bootstrapResponse
  }

  func effectivePolicy(
    credential: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    requests.append("effective")
    guard let effectiveResponse else { throw AgentHTTPTransportError.transportFailed }
    return effectiveResponse
  }
}

private struct PolicyTestFixture {
  let instanceId: String
  let deviceId: String
  let rootKey: P256.Signing.PrivateKey
  let authority: PolicyBootstrapAuthority
  let bootstrap: PolicyTrustBootstrapV2
  let envelope: EffectivePolicyEnvelopeV2

  init(
    instanceId: String = "123e4567-e89b-42d3-a456-426614174000",
    deviceId: String = "123e4567-e89b-42d3-a456-426614174001",
    rootKey: P256.Signing.PrivateKey? = nil
  ) throws {
    self.instanceId = instanceId
    self.deviceId = deviceId
    self.rootKey = rootKey ?? P256.Signing.PrivateKey()
    let rootKey = self.rootKey
    let rootPublicKey = Self.encode(rootKey.publicKey.x963Representation)
    let rootFingerprint = try EffectivePolicyProtocolV2.keyFingerprint(rootPublicKey)
    let deviceKeyFingerprint = Self.digest(Data("active-device-key".utf8))
    authority = PolicyBootstrapAuthority(
      instanceId: instanceId,
      deviceId: deviceId,
      activeDeviceKeyFingerprint: deviceKeyFingerprint,
      deviceAuthorityVersion: 9,
      canonicalOrigin: "https://control.brewmdm.example",
      expectedPolicyKeyEpoch: 3
    )

    var bootstrap = PolicyTrustBootstrapV2(
      instanceId: instanceId,
      deviceId: deviceId,
      deviceKeyFingerprint: deviceKeyFingerprint,
      deviceAuthorityVersion: 9,
      canonicalOrigin: "https://control.brewmdm.example",
      policyKeyEpoch: 3,
      policyRootPublicKey: rootPublicKey,
      policyRootFingerprint: rootFingerprint,
      signature: Self.placeholderSignature
    )
    bootstrap.signature = try Self.signature(
      rootKey,
      bytes: EffectivePolicyProtocolV2.buildBootstrapBytes(bootstrap)
    )
    self.bootstrap = bootstrap

    let payload = EffectivePolicyPayloadV2(
      formulae: EffectivePolicyRulesV2(
        admission: .open, allowed: [], required: [], prohibited: []),
      casks: EffectivePolicyRulesV2(
        admission: .open, allowed: [], required: [], prohibited: [])
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    var envelope = EffectivePolicyEnvelopeV2(
      instanceId: instanceId,
      deviceId: deviceId,
      baselineRevision: 7,
      effectiveRevision: 11,
      signingKeyEpoch: 3,
      issuedAt: 1_785_753_600,
      payload: payload,
      canonicalPayloadSha256: Self.digest(payloadBytes),
      canonicalPayloadLength: UInt64(payloadBytes.count),
      signatures: [EffectivePolicySignatureV2(epoch: 3, signature: Self.placeholderSignature)]
    )
    let signedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(envelope)
    envelope.signatures = [
      EffectivePolicySignatureV2(
        epoch: 3,
        signature: try Self.signature(rootKey, bytes: signedBytes)
      )
    ]
    self.envelope = envelope
  }

  private static func encode(_ data: Data) -> String {
    EffectivePolicyProtocolV2.encodeCanonicalBase64URL(data)
  }

  private static func digest(_ data: Data) -> String {
    encode(Data(SHA256.hash(data: data)))
  }

  private static func signature(_ key: P256.Signing.PrivateKey, bytes: Data) throws -> String {
    try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
      encode(try key.signature(for: bytes).rawRepresentation)
    )
  }

  fileprivate static let placeholderSignature =
    "lEOTu7dk0Yvn7z4J_sjOFS3A2IxOoehwCcwOM68mLLl0M7yLYt4w3ZPoTxhSRiJL-cDAHgLA2vnCJMDkCsqopA"
}
