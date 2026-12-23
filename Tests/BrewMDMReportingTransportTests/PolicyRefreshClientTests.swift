import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Policy refresh client")
struct PolicyRefreshClientTests {
  @Test("accepted, refused, and failed policy transactions persist distinct endpoint-clock reports")
  func applicationAcknowledgementsAreDistinctAndDurable() async throws {
    let fixture = try PolicyTestFixture()
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(
      fixture.bootstrap, authority: fixture.authority
    )
    let journal = InMemoryPolicyApplicationAcknowledgementJournal()
    let transport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200, retryAfter: nil, body: try JSONEncoder().encode(fixture.envelope)
      ),
      acknowledgementResponse: AgentHTTPResponse(
        statusCode: 503, retryAfter: nil, body: Data()
      )
    )
    let reporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: PolicyTestSessions(), transport: transport, journal: journal,
      now: { Date(timeIntervalSince1970: 1_785_753_600) },
      acknowledgementID: { "123e4567-e89b-42d3-a456-426614174099" }
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(), transport: transport, store: store,
      acknowledgementReporter: reporter
    )

    #expect(try await client.refresh(authority: fixture.authority) == .accepted)
    let pending = await journal.pending().map(\.acknowledgement)
    #expect(pending.count == 1)
    #expect(pending[0].outcome == .applied)
    #expect(pending[0].reason == nil)
    #expect(pending[0].occurredAt == "2026-08-03T10:40:00.000Z")
    #expect(await transport.acknowledgements.count == 1)

    let refusedReporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: PolicyTestSessions(), transport: transport, journal: journal,
      now: { Date(timeIntervalSince1970: 1_785_753_601) },
      acknowledgementID: { "123e4567-e89b-42d3-a456-426614174098" }
    )
    await refusedReporter.recordAndDeliver(
      effectiveRevision: 12, outcome: .refused, reason: "rollback"
    )
    let failedReporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: PolicyTestSessions(), transport: transport, journal: journal,
      now: { Date(timeIntervalSince1970: 1_785_753_602) },
      acknowledgementID: { "123e4567-e89b-42d3-a456-426614174097" }
    )
    await failedReporter.recordAndDeliver(
      effectiveRevision: 13, outcome: .failed, reason: "persistence-failure"
    )
    let outcomes = await journal.pending().map(\.acknowledgement)
    #expect(outcomes.map(\.outcome) == [.applied, .refused, .failed])
    #expect(outcomes.map(\.reason) == [nil, "rollback", "persistence-failure"])
  }

  @Test("an idempotent v3 refresh recovers or deduplicates the applied receipt")
  func appliedVersionLockReceiptRequiresAcceptedTransition() async throws {
    let fixture = try PolicyTestFixture()
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(
      fixture.bootstrap, authority: fixture.authority)
    let receiptTransport = PolicyVersionLockReceiptTransport()
    let receiptJournal = InMemoryVersionLockApplicationReceiptJournal()
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: PolicyTestSessions(), transport: receiptTransport, journal: receiptJournal,
      identity: try VersionLockReceiptIdentity(
        instanceID: fixture.instanceId, deviceID: fixture.deviceId,
        keyID: "123e4567-e89b-42d3-a456-426614174002",
        keyFingerprint: Data(SHA256.hash(data: fixture.rootKey.publicKey.x963Representation)),
        deviceAuthorityVersion: 9
      ),
      signingKey: PolicyVersionLockReceiptSigningKey(key: fixture.rootKey)
    )
    let transport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200, retryAfter: nil, body: try fixture.versionLockEnvelope()
      )
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(), transport: transport, store: store,
      versionLockReceiptReporter: reporter
    )

    #expect(try await client.refresh(authority: fixture.authority) == .accepted)
    #expect(try await client.refresh(authority: fixture.authority) == .idempotent)

    #expect(await receiptTransport.bodies.count == 1)
    #expect(try await receiptJournal.pending().isEmpty)
  }

  @Test("an idempotent v3 refresh recovers a receipt lost before durable enqueue")
  func idempotentVersionLockRefreshRecoversMissingReceipt() async throws {
    let fixture = try PolicyTestFixture()
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(
      fixture.bootstrap, authority: fixture.authority)
    let receiptTransport = PolicyVersionLockReceiptTransport()
    let receiptJournal = InMemoryVersionLockApplicationReceiptJournal()
    let reporter = VersionLockApplicationReceiptReporter(
      sessionAcquirer: PolicyTestSessions(), transport: receiptTransport, journal: receiptJournal,
      identity: try VersionLockReceiptIdentity(
        instanceID: fixture.instanceId, deviceID: fixture.deviceId,
        keyID: "123e4567-e89b-42d3-a456-426614174002",
        keyFingerprint: Data(SHA256.hash(data: fixture.rootKey.publicKey.x963Representation)),
        deviceAuthorityVersion: 9
      ),
      signingKey: FailOncePolicyVersionLockReceiptSigningKey(key: fixture.rootKey)
    )
    let transport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200, retryAfter: nil, body: try fixture.versionLockEnvelope()
      )
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(), transport: transport, store: store,
      versionLockReceiptReporter: reporter
    )

    #expect(try await client.refresh(authority: fixture.authority) == .accepted)
    #expect(await receiptTransport.bodies.isEmpty)
    #expect(try await client.refresh(authority: fixture.authority) == .idempotent)
    #expect(await receiptTransport.bodies.count == 1)
    #expect(try await receiptJournal.pending().isEmpty)
  }

  @Test("pending acknowledgement survives journal restart with the same lowercase UUID")
  func acknowledgementJournalRestarts() async throws {
    let directory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let acknowledgement = PolicyApplicationAcknowledgementV1(
      acknowledgementId: "123e4567-e89b-42d3-a456-426614174096",
      effectiveRevision: 14, outcome: .failed, reason: "persistence-failure",
      occurredAt: "2026-08-03T10:40:02.000Z"
    )
    let first = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let report = PolicyAcknowledgementReport(acknowledgement)
    #expect(try first.enqueue(report) == report)
    try first.markDelivered(acknowledgementID: acknowledgement.acknowledgementId)
    let restarted = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    #expect(try restarted.pending().isEmpty)
    let duplicate = PolicyApplicationAcknowledgementV1(
      acknowledgementId: "123e4567-e89b-42d3-a456-426614174095",
      effectiveRevision: 14, outcome: .failed, reason: "persistence-failure",
      occurredAt: "2026-08-03T10:45:00.000Z"
    )
    #expect(try restarted.enqueue(.init(duplicate)) == nil)
    #expect(try restarted.pending().isEmpty)
  }

  @Test("a real journal retries its pending acknowledgement after restart")
  func acknowledgementJournalRetriesAfterRestart() async throws {
    let directory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let acknowledgement = PolicyApplicationAcknowledgementV1(
      acknowledgementId: "123e4567-e89b-42d3-a456-426614174092",
      effectiveRevision: 15, outcome: .refused, reason: "rollback",
      occurredAt: "2026-08-03T10:40:03.000Z"
    )
    let first = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let report = PolicyAcknowledgementReport(acknowledgement)
    #expect(try first.enqueue(report) == report)

    let restarted = DarwinPolicyApplicationAcknowledgementJournal(testDirectory: directory)
    let transport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data()),
      acknowledgementResponse: AgentHTTPResponse(
        statusCode: 200, retryAfter: nil,
        body: Data(#"{"status":"committed","receivedAt":"2026-08-03T10:40:04Z"}"#.utf8)
      )
    )
    let reporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: PolicyTestSessions(), transport: transport, journal: restarted
    )

    await reporter.flushPending()

    #expect(await transport.acknowledgements.count == 1)
    #expect(try restarted.pending().isEmpty)
  }

  @Test("journal refuses corrupt records and unsafe record paths")
  func acknowledgementJournalRejectsCorruptAndUnsafeFiles() async throws {
    let corruptDirectory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: corruptDirectory) }
    let recordName = "policy-application-acknowledgements.v1"
    let corruptRecord = corruptDirectory.appendingPathComponent(recordName)
    try Data("corrupt".utf8).write(to: corruptRecord)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: corruptRecord.path
    )
    let corrupt = DarwinPolicyApplicationAcknowledgementJournal(
      testDirectory: corruptDirectory
    )
    #expect(throws: PolicyApplicationAcknowledgementDeliveryError.rejected) {
      _ = try corrupt.pending()
    }

    let unsafeDirectory = try makePolicyAcknowledgementTestDirectory()
    defer { try? FileManager.default.removeItem(at: unsafeDirectory) }
    let target = unsafeDirectory.appendingPathComponent("target")
    try Data("target".utf8).write(to: target)
    let unsafeRecord = unsafeDirectory.appendingPathComponent(recordName)
    try FileManager.default.createSymbolicLink(
      at: unsafeRecord, withDestinationURL: target
    )
    let unsafe = DarwinPolicyApplicationAcknowledgementJournal(
      testDirectory: unsafeDirectory
    )
    #expect(throws: PolicyApplicationAcknowledgementDeliveryError.self) {
      _ = try unsafe.pending()
    }
  }

  @Test("an older losing refresh stays unacknowledged while a genuine rollback reports refused")
  func rollbackAcknowledgementsDistinguishLosingWriters() async throws {
    let initial = try PolicyTestFixture(effectiveRevision: 11)
    let rollback = try PolicyTestFixture(rootKey: initial.rootKey, effectiveRevision: 10)
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(initial.bootstrap, authority: initial.authority)
    #expect(try await PolicyTrustManager(store: store).accept(initial.envelope) == .accepted)
    let journal = InMemoryPolicyApplicationAcknowledgementJournal()
    let transport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200, retryAfter: nil, body: try rollback.versionLockEnvelope()
      ),
      acknowledgementResponse: acknowledgementReceipt()
    )
    let receiptTransport = PolicyVersionLockReceiptTransport()
    let receiptJournal = InMemoryVersionLockApplicationReceiptJournal()
    let reporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: PolicyTestSessions(), transport: transport, journal: journal,
      acknowledgementID: { "123e4567-e89b-42d3-a456-426614174094" }
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(), transport: transport, store: store,
      acknowledgementReporter: reporter,
      versionLockReceiptReporter: try versionLockReporter(
        fixture: rollback, transport: receiptTransport, journal: receiptJournal
      )
    )

    await #expect(throws: PolicyRefreshError.responseRejected) {
      _ = try await client.refresh(authority: initial.authority)
    }
    #expect(await journal.pending().isEmpty)
    #expect(await transport.acknowledgements.isEmpty)
    #expect(await receiptTransport.bodies.isEmpty)
    #expect(try await receiptJournal.pending().isEmpty)

    let genuineRollback = try PolicyTestFixture(
      rootKey: initial.rootKey, baselineRevision: 8, effectiveRevision: 11
    )
    let genuineJournal = InMemoryPolicyApplicationAcknowledgementJournal()
    let genuineTransport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200, retryAfter: nil, body: try genuineRollback.versionLockEnvelope()
      ),
      acknowledgementResponse: acknowledgementReceipt()
    )
    let genuineReceiptTransport = PolicyVersionLockReceiptTransport()
    let genuineReceiptJournal = InMemoryVersionLockApplicationReceiptJournal()
    let genuineReporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: PolicyTestSessions(), transport: genuineTransport, journal: genuineJournal,
      acknowledgementID: { "123e4567-e89b-42d3-a456-426614174092" }
    )
    let genuineClient = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(), transport: genuineTransport, store: store,
      acknowledgementReporter: genuineReporter,
      versionLockReceiptReporter: try versionLockReporter(
        fixture: genuineRollback, transport: genuineReceiptTransport, journal: genuineReceiptJournal
      )
    )
    await #expect(throws: PolicyRefreshError.responseRejected) {
      _ = try await genuineClient.refresh(authority: initial.authority)
    }
    #expect(await genuineTransport.acknowledgements.count == 1)
    #expect(await genuineJournal.pending().isEmpty)
    #expect(await genuineReceiptTransport.bodies.count == 1)
    #expect(try await genuineReceiptJournal.pending().isEmpty)

  }

  @Test("a rollback with an independently advanced effective revision remains acknowledged")
  func effectiveRevisionAdvanceStillAcknowledgesRollback() async throws {
    let initial = try PolicyTestFixture(effectiveRevision: 11)
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(
      initial.bootstrap, authority: initial.authority
    )
    #expect(try await PolicyTrustManager(store: store).accept(initial.envelope) == .accepted)
    let effectiveAdvance = try PolicyTestFixture(rootKey: initial.rootKey, baselineRevision: 6, effectiveRevision: 12)
    let effectiveAdvanceJournal = InMemoryPolicyApplicationAcknowledgementJournal()
    let effectiveAdvanceTransport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try JSONEncoder().encode(effectiveAdvance.envelope)),
      acknowledgementResponse: acknowledgementReceipt()
    )
    let effectiveAdvanceClient = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(), transport: effectiveAdvanceTransport, store: store,
      acknowledgementReporter: PolicyApplicationAcknowledgementReporter(
        sessionAcquirer: PolicyTestSessions(), transport: effectiveAdvanceTransport, journal: effectiveAdvanceJournal, acknowledgementID: { "123e4567-e89b-42d3-a456-426614174091" })
    )
    await #expect(throws: PolicyRefreshError.responseRejected) {
      _ = try await effectiveAdvanceClient.refresh(authority: initial.authority)
    }
    #expect(await effectiveAdvanceTransport.acknowledgements.count == 1)
    #expect(await effectiveAdvanceJournal.pending().isEmpty)
  }

  @Test("a rollback with an independently advanced signing epoch remains acknowledged")
  func signingEpochAdvanceStillAcknowledgesRollback() async throws {
    let initial = try PolicyTestFixture(effectiveRevision: 11)
    let rotatedStore = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: rotatedStore).bootstrap(initial.bootstrap, authority: initial.authority)
    #expect(try await PolicyTrustManager(store: rotatedStore).accept(initial.envelope) == .accepted)
    let nextRoot = P256.Signing.PrivateKey()
    try await PolicyTrustManager(store: rotatedStore).transition(initial.transition(to: nextRoot))
    let signingAdvance = try PolicyTestFixture(instanceId: initial.instanceId, deviceId: initial.deviceId, rootKey: nextRoot, policyKeyEpoch: 4, baselineRevision: 7, effectiveRevision: 11)
    let signingAdvanceJournal = InMemoryPolicyApplicationAcknowledgementJournal()
    let signingAdvanceTransport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try JSONEncoder().encode(signingAdvance.envelope)),
      acknowledgementResponse: acknowledgementReceipt()
    )
    let signingAdvanceClient = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(), transport: signingAdvanceTransport, store: rotatedStore,
      acknowledgementReporter: PolicyApplicationAcknowledgementReporter(
        sessionAcquirer: PolicyTestSessions(), transport: signingAdvanceTransport, journal: signingAdvanceJournal, acknowledgementID: { "123e4567-e89b-42d3-a456-426614174090" })
    )
    await #expect(throws: PolicyRefreshError.responseRejected) {
      _ = try await signingAdvanceClient.refresh(authority: initial.authority)
    }
    #expect(await signingAdvanceTransport.acknowledgements.count == 1)
    #expect(await signingAdvanceJournal.pending().isEmpty)
  }

  @Test("persistence failures remain acknowledged as refused")
  func persistenceFailureRemainsAcknowledgedAsRefused() async throws {
    let initial = try PolicyTestFixture(effectiveRevision: 11)
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(initial.bootstrap, authority: initial.authority)
    #expect(try await PolicyTrustManager(store: store).accept(initial.envelope) == .accepted)
    let failedJournal = InMemoryPolicyApplicationAcknowledgementJournal()
    let failureAcknowledgementTransport = PolicyTestTransport(
      acknowledgementResponse: AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
    )
    let failedReporter = PolicyApplicationAcknowledgementReporter(
      sessionAcquirer: PolicyTestSessions(), transport: failureAcknowledgementTransport,
      journal: failedJournal,
      acknowledgementID: { "123e4567-e89b-42d3-a456-426614174093" }
    )
    let failureTransport = PolicyTestTransport(
      effectiveResponse: AgentHTTPResponse(
        statusCode: 200, retryAfter: nil, body: try JSONEncoder().encode(initial.envelope)
      ),
      acknowledgementResponse: AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data()),
      onEffective: { await store.failNextTransaction(with: .persistenceFailure) }
    )
    let failedClient = PolicyRefreshClient(
      sessionAcquirer: PolicyTestSessions(), transport: failureTransport, store: store,
      acknowledgementReporter: failedReporter
    )
    await #expect(throws: PolicyRefreshError.unavailable) {
      _ = try await failedClient.refresh(authority: initial.authority)
    }
    let failedPending = await failedJournal.pending()
    #expect(failedPending.map(\.acknowledgement.reason) == ["persistence-failure"])
  }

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

  @Test("a rejected effective-policy credential is invalidated and reacquired once")
  func effectivePolicy401RemintsSessionWithoutChangingRetryPolicy() async throws {
    let fixture = try PolicyTestFixture()
    let store = InMemoryPolicyTrustStore()
    try await PolicyTrustManager(store: store).bootstrap(
      fixture.bootstrap, authority: fixture.authority
    )
    let rejected = try DeviceSessionCredential(
      bytes: Data(repeating: 0x55, count: 32)
    )
    let replacement = try DeviceSessionCredential(
      bytes: Data(repeating: 0x66, count: 32)
    )
    let sessions = PolicyTestRetryingSessions(results: [
      .success(rejected), .success(replacement),
    ])
    let transport = PolicyRefresh401ThenSuccessTransport(responses: [
      AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data()),
      AgentHTTPResponse(
        statusCode: 200, retryAfter: nil, body: try JSONEncoder().encode(fixture.envelope)
      ),
    ])
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions, transport: transport, store: store
    )

    #expect(try await client.refresh(authority: fixture.authority) == .accepted)
    #expect(await sessions.count == 2)
    #expect(await sessions.invalidated == [Data(repeating: 0x55, count: 32)])
    #expect(
      await transport.credentials == [
        Data(repeating: 0x55, count: 32), Data(repeating: 0x66, count: 32),
      ])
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

  @Test("a new enrolment with the same instance gets policy under its own root", arguments: [false, true])
  func sameInstanceNewDeviceRefreshes(keyChanged: Bool) async throws {
    let stale = try PolicyTestFixture()
    let fresh = try PolicyTestFixture(
      instanceId: stale.instanceId,
      deviceId: "423e4567-e89b-42d3-a456-426614174001",
      rootKey: keyChanged ? nil : stale.rootKey, policyKeyEpoch: keyChanged ? 4 : 3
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
      .success(try DeviceSessionCredential(bytes: Data(0..<32))),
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

  @Test("temporarily unavailable bootstrap preserves the enrollment-session retry path", arguments: [502, 503, 504])
  func unavailableBootstrapCanRetry(_ status: Int) async throws {
    let fixture = try PolicyTestFixture()
    let sessions = PolicyTestSessions()
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())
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

  @Test("a missing initial effective policy is an empty desired state and an unreachable one is retryable", arguments: [404, 502, 503, 504])
  func missingInitialEffectivePolicyConvergesToNoAssignedPolicy(_ status: Int) async throws {
    let expected: PolicyRefreshError = status == 404 ? .noPolicyAssigned : .unavailable
    let fixture = try PolicyTestFixture()
    let sessions = PolicyTestSessions()
    let transport = PolicyTestTransport(
      bootstrapResponse: AgentHTTPResponse(
        statusCode: 200,
        retryAfter: nil,
        body: try JSONEncoder().encode(fixture.bootstrap)
      ),
      effectiveResponse: AgentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())
    )
    let client = PolicyRefreshClient(
      sessionAcquirer: sessions,
      transport: transport,
      store: InMemoryPolicyTrustStore()
    )

    do {
      _ = try await client.refresh(authority: fixture.authority)
      Issue.record("expected no assigned policy result")
    } catch let error as PolicyRefreshError {
      #expect(error == expected)
    } catch {
      Issue.record("unexpected policy refresh error: \(error)")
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

func makePolicyAcknowledgementTestDirectory() throws -> URL {
  let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    .appendingPathComponent("brewmdm-policy-ack-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(
    at: directory, withIntermediateDirectories: false,
    attributes: [.posixPermissions: 0o700]
  )
  try FileManager.default.setAttributes(
    [.posixPermissions: 0o700], ofItemAtPath: directory.path
  )
  guard chown(directory.path, geteuid(), getegid()) == 0,
    chmod(directory.path, S_IRWXU) == 0
  else { throw PolicyApplicationAcknowledgementDeliveryError.unavailable }
  return directory
}

private actor PolicyTestRetryingSessions: DeviceSessionAcquiring {
  private var results: [Result<DeviceSessionCredential, DeviceSessionAcquisitionError>]
  private(set) var count = 0
  private(set) var invalidated: [Data] = []

  init(results: [Result<DeviceSessionCredential, DeviceSessionAcquisitionError>]) {
    self.results = results
  }

  func acquireSession() throws -> DeviceSessionCredential {
    count += 1
    return try results.removeFirst().get()
  }

  func invalidateSession(rejectedCredential: DeviceSessionCredential) {
    invalidated.append(rejectedCredential.withUnsafeBytes { Data($0) })
  }
}

private actor PolicyRefresh401ThenSuccessTransport: PolicyHTTPTransport {
  private var responses: [AgentHTTPResponse]
  private(set) var credentials: [Data] = []

  init(responses: [AgentHTTPResponse]) {
    self.responses = responses
  }

  func policyTrustBootstrap(
    credential: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidResponse
  }

  func effectivePolicy(
    credential: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    credentials.append(credential.withUnsafeBytes { Data($0) })
    return responses.removeFirst()
  }
}

private actor PolicyTestTransport: PolicyHTTPTransport, PolicyApplicationAcknowledgementTransport {
  private let bootstrapResponse: AgentHTTPResponse?
  private let effectiveResponse: AgentHTTPResponse?
  private let acknowledgementResponse: AgentHTTPResponse?
  private let onEffective: @Sendable () async -> Void
  private(set) var requests: [String] = []
  private(set) var acknowledgements: [Data] = []

  init(
    bootstrapResponse: AgentHTTPResponse? = nil,
    effectiveResponse: AgentHTTPResponse? = nil,
    acknowledgementResponse: AgentHTTPResponse? = nil,
    onEffective: @escaping @Sendable () async -> Void = {}
  ) {
    self.bootstrapResponse = bootstrapResponse
    self.effectiveResponse = effectiveResponse
    self.acknowledgementResponse = acknowledgementResponse
    self.onEffective = onEffective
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
  ) async throws -> AgentHTTPResponse {
    requests.append("effective")
    await onEffective()
    guard let effectiveResponse else { throw AgentHTTPTransportError.transportFailed }
    return effectiveResponse
  }

  func policyApplicationAcknowledgement(
    body: Data, deliveryID _: PolicyDeliveryID?, credential: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    acknowledgements.append(body)
    guard let acknowledgementResponse else { throw AgentHTTPTransportError.transportFailed }
    return acknowledgementResponse
  }
}

private actor PolicyVersionLockReceiptTransport: VersionLockApplicationReceiptTransport {
  private(set) var bodies: [Data] = []

  func versionLockApplicationReceipt(
    body: Data, credential _: DeviceSessionCredential
  ) -> AgentHTTPResponse {
    bodies.append(body)
    return AgentHTTPResponse(
      statusCode: 200, retryAfter: nil,
      body: Data(#"{"status":"committed","receivedAt":"2026-09-06T12:00:00Z"}"#.utf8),
      contentType: "application/json", contentEncoding: nil, cacheControl: "no-store"
    )
  }
}

private struct PolicyVersionLockReceiptSigningKey: DeviceIdentitySigningKey {
  let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
  let key: P256.Signing.PrivateKey
  func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
  func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
    #expect(purpose == .versionLockApplicationReceiptV1)
    return try key.signature(for: message).rawRepresentation
  }
}

private final class FailOncePolicyVersionLockReceiptSigningKey:
  DeviceIdentitySigningKey, @unchecked Sendable
{
  let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
  private let key: P256.Signing.PrivateKey
  private let lock = NSLock()
  private var failed = false

  init(key: P256.Signing.PrivateKey) { self.key = key }
  func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
  func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
    let shouldFail = lock.withLock {
      if failed { return false }
      failed = true
      return true
    }
    if shouldFail { throw DeviceIdentityError.signingFailed }
    #expect(purpose == .versionLockApplicationReceiptV1)
    return try key.signature(for: message).rawRepresentation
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
    rootKey: P256.Signing.PrivateKey? = nil,
    policyKeyEpoch: UInt64 = 3,
    baselineRevision: UInt64 = 7,
    effectiveRevision: UInt64 = 11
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
      expectedPolicyKeyEpoch: policyKeyEpoch
    )

    var bootstrap = PolicyTrustBootstrapV2(
      instanceId: instanceId,
      deviceId: deviceId,
      deviceKeyFingerprint: deviceKeyFingerprint,
      deviceAuthorityVersion: 9,
      canonicalOrigin: "https://control.brewmdm.example",
      policyKeyEpoch: policyKeyEpoch,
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
      baselineRevision: baselineRevision,
      effectiveRevision: effectiveRevision,
      signingKeyEpoch: policyKeyEpoch,
      issuedAt: 1_785_753_600,
      payload: payload,
      canonicalPayloadSha256: Self.digest(payloadBytes),
      canonicalPayloadLength: UInt64(payloadBytes.count),
      signatures: [EffectivePolicySignatureV2(
        epoch: policyKeyEpoch, signature: Self.placeholderSignature
      )]
    )
    let signedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(envelope)
    envelope.signatures = [
      EffectivePolicySignatureV2(
        epoch: policyKeyEpoch,
        signature: try Self.signature(rootKey, bytes: signedBytes)
      )
    ]
    self.envelope = envelope
  }

  func versionLockEnvelope() throws -> Data {
    guard
      var root = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope))
        as? [String: Any],
      var payload = root["payload"] as? [String: Any]
    else { throw VersionLockProtocolError.invalidProtocol }
    root["schemaId"] = "urn:brewmdm:protocol:effective-policy:v3"
    root["protocolVersion"] = 3
    payload["schemaRevision"] = "brewmdm.effective-policy/v3"
    payload["versionLockAssignment"] = [
      "schemaId": "urn:brewmdm:protocol:version-lock-assignment:v1",
      "schemaVersion": 1,
      "semantic": "advisory-desired-state",
      "requiredConsumerCapability": VersionLockProtocolV1.capability,
      "effectiveRevision": envelope.effectiveRevision,
      "manifestDigest": String(repeating: "a", count: 64),
      "snapshotId": "snapshot-1",
      "issuedAt": "2026-09-06T12:00:00Z",
    ]
    let v3Payload = try JSONDecoder().decode(
      EffectivePolicyPayloadV3.self, from: JSONSerialization.data(withJSONObject: payload)
    )
    let canonicalPayload = try VersionLockProtocolV1.canonicalEffectivePolicyPayloadV3(v3Payload)
    root["payload"] = payload
    root["canonicalPayloadLength"] = canonicalPayload.count
    root["canonicalPayloadSha256"] = Self.digest(canonicalPayload)
    var v3 = try JSONDecoder().decode(
      EffectivePolicyEnvelopeV3.self, from: JSONSerialization.data(withJSONObject: root)
    )
    v3.signatures = [
      .init(
        epoch: v3.signingKeyEpoch,
        signature: try Self.signature(
          rootKey,
          bytes: VersionLockProtocolV1.buildEffectivePolicySignedBytesV3(
            v3, capabilities: [VersionLockProtocolV1.capability]
          )
        ))
    ]
    return try JSONEncoder().encode(v3)
  }

  func transition(to nextRoot: P256.Signing.PrivateKey) throws -> PolicyTrustTransitionV2 {
    let currentPublicKey = Self.encode(rootKey.publicKey.x963Representation)
    let nextPublicKey = Self.encode(nextRoot.publicKey.x963Representation)
    var transition = PolicyTrustTransitionV2(
      instanceId: instanceId,
      currentKeyEpoch: envelope.signingKeyEpoch,
      currentKeyFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(currentPublicKey),
      nextKeyEpoch: envelope.signingKeyEpoch + 1,
      nextPolicyRootPublicKey: nextPublicKey,
      nextKeyFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(nextPublicKey),
      rootSignature: Self.placeholderSignature,
      newKeyProof: Self.placeholderSignature
    )
    transition.rootSignature = try Self.signature(
      rootKey, bytes: EffectivePolicyProtocolV2.buildTransitionBytes(transition)
    )
    transition.newKeyProof = try Self.signature(
      nextRoot,
      bytes: EffectivePolicyProtocolV2.buildTransitionBytes(transition, proofOfPossession: true)
    )
    return transition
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

private func acknowledgementReceipt() -> AgentHTTPResponse {
  AgentHTTPResponse(
    statusCode: 200, retryAfter: nil,
    body: Data(#"{"status":"committed","receivedAt":"2026-09-06T12:00:00Z"}"#.utf8)
  )
}

private func versionLockReporter(
  fixture: PolicyTestFixture,
  transport: any VersionLockApplicationReceiptTransport,
  journal: InMemoryVersionLockApplicationReceiptJournal
) throws -> VersionLockApplicationReceiptReporter {
  VersionLockApplicationReceiptReporter(
    sessionAcquirer: PolicyTestSessions(), transport: transport, journal: journal,
    identity: try VersionLockReceiptIdentity(
      instanceID: fixture.instanceId, deviceID: fixture.deviceId,
      keyID: "123e4567-e89b-42d3-a456-426614174002",
      keyFingerprint: Data(SHA256.hash(data: fixture.rootKey.publicKey.x963Representation)),
      deviceAuthorityVersion: 9
    ),
    signingKey: PolicyVersionLockReceiptSigningKey(key: fixture.rootKey)
  )
}
