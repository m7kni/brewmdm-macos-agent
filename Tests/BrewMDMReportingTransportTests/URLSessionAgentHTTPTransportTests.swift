import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("URLSession agent HTTP transport", .serialized)
struct URLSessionAgentHTTPTransportTests {
  @Test("companion notices use authenticated JSON POSTs without an idempotency header")
  func companionNoticeRoutes() async throws {
    let credential = try DeviceSessionCredential(bytes: Data(0...31))
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: []))
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let localUser = #"{"kind":"local-macos-user","uid":501,"auditSessionId":100001}"#
    let query = Data(#"{"schemaVersion":1,"localUser":\#(localUser)}"#.utf8)
    let receipt = Data(
      #"{"schemaVersion":1,"messageId":"10000000-0000-4000-8000-000000000001","event":"acknowledged","localUser":\#(localUser)}"#.utf8
    )
    _ = try await transport.companionNotices(body: query, credential: credential)
    _ = try await transport.companionNoticeReceipt(body: receipt, credential: credential)

    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.map(\.path) == ["/agent/v1/notices/query", "/agent/v1/notices/receipts"])
    #expect(requests.map(\.body) == [query, receipt])
    for request in requests {
      #expect(request.method == "POST")
      #expect(request.authorization == "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
      #expect(request.contentType == "application/json")
      #expect(request.idempotencyKey == nil)
    }
  }
  @Test("authenticated Mac facts match the shared V4 contract, including uncollected values", arguments: [false, true])
  func macOSFactsReportWireContract(uncollected: Bool) async throws {
    let credential = try DeviceSessionCredential(bytes: Data(0...31))
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: []))
    defer { AgentHTTPStubURLProtocol.reset() }
    let client = DeviceFactsReportClient(
      macOSCollector: try macOSFactsFixtureCollector(uncollected: uncollected),
      sessionAcquirer: MacOSFactsFixtureSession(credential: credential),
      transport: try makeTransport()
    )

    try await client.report()

    let request = try #require(AgentHTTPStubURLProtocol.capturedRequests().first)
    #expect(request.method == "POST")
    #expect(request.path == "/agent/v1/device-facts")
    #expect(request.authorization == "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
    #expect(request.contentType == "application/json")
    #expect(request.idempotencyKey == nil)
    let facts = try DeviceFactsProtocolV4.decode(request.body)
    var expected = try macOSFactsProtocolVector()
    // The daemon has no read surface for the pair, regardless of its enrolment prefix.
    expected.homebrewPrefixObservations = nil
    if uncollected {
      expected.hardware.serialNumber = nil
      expected.runtime.uptimeSeconds = nil
      expected.runtime.lastBootAt = nil
      expected.security.fileVaultEnabled = nil
      expected.security.secureBoot = nil
      expected.configurationProfiles = nil
    }
    #expect(facts.collectedAt == expected.collectedAt)
    #expect(facts.operatingSystem == expected.operatingSystem)
    #expect(facts.hardware == expected.hardware)
    #expect(facts.runtime == expected.runtime)
    #expect(facts.security == expected.security)
    #expect(facts.configurationProfiles == expected.configurationProfiles)
    #expect(facts.homebrewPrefixObservations == expected.homebrewPrefixObservations)
    #expect(facts.commandLineTools == .init(
      state: uncollected ? .undetermined : .installed,
      version: nil,
      path: uncollected ? nil : "/Library/Developer/CommandLineTools"
    ))
  }

  @Test("synthetic post-enrolment challenge refusals separate HTTP evidence from endpoint rejection")
  func syntheticPostEnrollmentRefusalAttribution() async throws {
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://device.example.invalid")),
      protocolClasses: [AgentHTTPStubURLProtocol.self]
    )
    let deviceID = "10000000-0000-4000-8000-000000000001"
    let keyID = "20000000-0000-4000-8000-000000000001"
    let instanceID = "30000000-0000-4000-8000-000000000001"
    let client = DeviceSessionClient(
      instanceId: instanceID,
      deviceId: deviceID,
      keyId: keyID,
      proofBuilder: DeviceIdentityProofBuilder(signingKey: RefusalFixtureSigningKey()),
      transport: transport,
      idempotencyKey: { "unused-fixture-key" }
    )
    let candidateJSON =
      #"{"deviceId":"\#(deviceID)","keyId":"\#(keyID)","#
      + #""readerCapabilities":["local-homebrew-writes-reader/v1","managed-scripts-reader/v3","managed-tap-trust-reader/v3","#
      + #""upgrade-safety-reader/v1","version-ceilings-enforcement/v1","version-locking-projection-reader/v1","#
      + #""version-locking-visibility/v1"],"#
      + #""schemaId":"urn:brewmdm:protocol:reader-capability-candidate:v10"}"#
    let candidate = Data(candidateJSON.utf8)
    // Bind the synthetic challenge to the exact candidate bytes.
    let validChallenge = try JSONSerialization.data(withJSONObject: [
      "messageType": "proof-challenge",
      "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
      "instanceId": instanceID,
      "proofKind": "device-session",
      "challenge": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(0...31)),
      "challengeId": "123e4567-e89b-42d3-a456-426614174001",
      "deviceId": deviceID,
      "keyId": keyID,
      "method": "POST",
      "registeredRoute": "/agent/v1/authentication/session",
      "issuedAt": 1_786_000_000,
      "expiresAt": 1_786_000_300,
      "bodyDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: candidate))
      ),
    ], options: [.sortedKeys])
    let notAChallenge = Data("{}".utf8)
    defer { AgentHTTPStubURLProtocol.reset() }

    // A 407 points to proxy authentication if surfaced as HTTP; a 403 alone does not
    // identify its origin. Neither should advance to signing, even with a valid challenge.
    // A 200 with an invalid body instead reaches challenge validation and fails there.
    for (status, body) in [(407, validChallenge), (403, validChallenge), (200, notAChallenge)] {
      AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: status, bodyChunks: [body]))
      let response = try await transport.challenge(body: candidate)
      #expect(response.statusCode == status)
      #expect(response.body == body)

      // The session error alone does not identify the refusal's source.
      await #expect(throws: DeviceSessionAcquisitionError.terminal) {
        _ = try await client.acquireSession()
      }
      let requests = AgentHTTPStubURLProtocol.capturedRequests()
      #expect(requests.map(\.path) == Array(repeating: "/agent/v1/authentication/challenges", count: 2))
      #expect(requests.map(\.body) == [candidate, candidate])
    }
  }

  @Test("script result retries post the exact record and require a matching run receipt")
  func managedScriptResultReplay() async throws {
    defer { AgentHTTPStubURLProtocol.reset() }
    let origin = "https://device.example.invalid"
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: origin)), protocolClasses: [AgentHTTPStubURLProtocol.self]
    )
    let credential = try DeviceSessionCredential(bytes: Data(0...31))
    let instance = "30000000-0000-4000-8000-000000000001"
    let device = "30000000-0000-4000-8000-000000000002"
    let run = "40000000-0000-4000-8000-000000000001"
    let body = Data("""
      {"schemaId":"urn:brewmdm:protocol:managed-script-result:v1","instanceId":"\(instance)","deviceId":"\(device)",
       "effectiveRevision":20,"scriptId":"10000000-0000-4000-8000-000000000001","scriptRevision":7,
       "runId":"\(run)","purpose":"admin","startedAt":1800000001,"durationMilliseconds":25,
       "outcome":{"kind":"exited","exitCode":0},"stdout":{"maskedText":"fixture","truncated":false},
       "stderr":{"maskedText":"","truncated":false}}
      """.utf8)
    for reply in [device, run] {
      let receipt = #"{"status":"replayed","receipt":{"runId":"\#(reply)","acceptedAt":"2026-09-06T12:00:00Z"}}"#
      AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, headers: [
        "Content-Type": "application/json", "Cache-Control": "no-store",
      ], bodyChunks: [Data(receipt.utf8)]))
      do {
        try await transport.submitScriptResult(
          body, origin: origin, runID: run, bodyLimit: Int(ManagedScriptLimitsV1.adminResultIngressBytes),
          credential: credential
        )
        #expect(reply == run)
      } catch AgentHTTPTransportError.invalidResponse {
        #expect(reply != run)
      }
      let request = try #require(AgentHTTPStubURLProtocol.capturedRequests().first)
      #expect(request.path == "/agent/v1/scripts/results")
      #expect(request.method == "POST")
      #expect(request.body == body)
      #expect(request.authorization != nil)
    }
  }

  @Test("a script result refused as invalid or conflicting is final, and other failures stay retryable",
    arguments: [400, 409, 401, 503])
  func managedScriptResultRefusal(status: Int) async throws {
    defer { AgentHTTPStubURLProtocol.reset() }
    let origin = "https://device.example.invalid"
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: origin)), protocolClasses: [AgentHTTPStubURLProtocol.self]
    )
    let credential = try DeviceSessionCredential(bytes: Data(0...31))
    let run = "40000000-0000-4000-8000-000000000001"
    let body = Data("""
      {"schemaId":"urn:brewmdm:protocol:managed-script-result:v1","instanceId":"30000000-0000-4000-8000-000000000001",
       "deviceId":"30000000-0000-4000-8000-000000000002","effectiveRevision":20,
       "scriptId":"10000000-0000-4000-8000-000000000001","scriptRevision":7,"runId":"\(run)","purpose":"attribute",
       "startedAt":1800000001,"durationMilliseconds":25,"outcome":{"kind":"exited","exitCode":3},
       "stdout":{"maskedText":"","truncated":false},"stderr":{"maskedText":"","truncated":false}}
      """.utf8)
    let failure = #"{"error":"invalid-request","cause":"fixture","retryable":false,"requestId":"fixture"}"#
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: status, headers: [
      "Content-Type": "application/json", "Cache-Control": "no-store",
    ], bodyChunks: [Data(failure.utf8)]))
    let refused = [400, 409].contains(status)
    do {
      try await transport.submitScriptResult(
        body, origin: origin, runID: run, bodyLimit: Int(ManagedScriptLimitsV1.attributeResultIngressBytes),
        credential: credential
      )
      Issue.record("a refusal was read as a receipt")
    } catch ScriptResultSubmissionError.rejected {
      #expect(refused)
    } catch AgentHTTPTransportError.invalidResponse {
      #expect(!refused)
    }
    let request = try #require(AgentHTTPStubURLProtocol.capturedRequests().first)
    #expect(request.path == "/agent/v1/scripts/results")
    #expect(request.body == body)
  }

  @Test("version-lock application receipts use the fixed authenticated JSON route")
  func versionLockApplicationReceiptWireContract() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, headers: [
      "Content-Type": "application/json", "Cache-Control": "no-store",
    ], bodyChunks: [Data(#"{"status":"committed","receivedAt":"2026-09-06T12:00:00Z"}"#.utf8)]))
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))
    let signature = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
      Data(repeating: 0, count: 31) + Data([1]) + Data(repeating: 0, count: 31) + Data([1])
    )
    let body = try JSONSerialization.data(withJSONObject: [
      "schemaId": "urn:brewmdm:protocol:version-lock-application-receipt:v1", "protocolVersion": 1,
      "instanceId": "10000000-0000-4000-8000-000000000001", "deviceId": "20000000-0000-4000-8000-000000000001",
      "deviceKeyId": "30000000-0000-4000-8000-000000000001", "deviceKeyFingerprint": DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(repeating: 0, count: 32)),
      "deviceAuthorityVersion": 1, "receiptId": "40000000-0000-4000-8000-000000000001", "effectiveRevision": 1,
      "manifestDigest": String(repeating: "a", count: 64), "outcome": "applied", "occurredAt": "2026-09-06T12:00:00Z",
      "signature": ["purpose": "version-lock-application-receipt-v1", "domain": "brewmdm version-lock-application-receipt v1", "algorithm": "p256-sha256-p1363", "value": signature],
    ], options: [.sortedKeys])
    _ = try await transport.versionLockApplicationReceipt(body: body, credential: credential)
    let request = try #require(AgentHTTPStubURLProtocol.capturedRequests().first)
    #expect(request.method == "POST")
    #expect(request.path == "/agent/v1/version-lock/application-receipts")
    #expect(request.body == body)
    #expect(request.contentType == "application/json")
    #expect(request.idempotencyKey == nil)
  }

  @Test("setup progress asks only for the authenticated device's current read")
  func setupProgressWireContract() async throws {
    let body = Data(#"{"tasks":[]}"#.utf8)
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: [body]))
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(0...31))

    let response = try await transport.setupProgress(credential: credential)
    #expect(response.statusCode == 200)
    #expect(response.body == body)
    let request = try #require(AgentHTTPStubURLProtocol.capturedRequests().first)
    #expect(request.method == "GET")
    #expect(request.path == "/agent/v1/setup-progress")
    #expect(request.query == nil)
    #expect(request.body.isEmpty)
    #expect(request.authorization == "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
    #expect(request.contentType == nil)
    #expect(request.idempotencyKey == nil)
  }

  @Test("custom attribute definitions are read without a body or a content type, and values are posted as JSON")
  func customAttributeWireContract() async throws {
    let values = Data(#"{"values":[]}"#.utf8)
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: []))
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(0...31))

    _ = try await transport.customAttributeDefinitions(credential: credential)
    _ = try await transport.customAttributeValues(body: values, credential: credential)

    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    try #require(requests.count == 2)
    #expect(requests.map(\.method) == ["GET", "POST"])
    #expect(requests.allSatisfy { $0.path == "/api/v1/agent/custom-attributes" && $0.query == nil })
    #expect(requests[0].body.isEmpty)
    #expect(requests[0].contentType == nil)
    #expect(requests[1].body == values)
    #expect(requests[1].contentType == "application/json")
  }

  @Test("endpoint log streaming uses the fixed authenticated GET and gzip POST routes")
  func endpointLogStreamingWireContract() async throws {
    let responseHeaders = ["Content-Type": "application/json", "Cache-Control": "no-store"]
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, headers: responseHeaders, bodyChunks: [Data("{}".utf8)])
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))
    let batch = Data(repeating: 7, count: Int(EndpointLogStreamLimitsV1.outerIngressBytes))

    _ = try await transport.endpointLogStreamConfiguration(credential: credential)
    _ = try await transport.endpointLogBatch(body: batch, credential: credential)

    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.map(\.method) == ["GET", "POST"])
    #expect(requests.map(\.path) == [
      "/agent/v1/endpoint-log-stream/configuration",
      "/agent/v1/endpoint-log-stream/batches",
    ])
    #expect(requests[0].body.isEmpty)
    #expect(requests[0].contentType == nil)
    #expect(requests[0].contentEncoding == nil)
    #expect(requests[1].body == batch)
    #expect(requests[1].contentType == "application/json")
    #expect(requests[1].contentEncoding == "gzip")
    #expect(requests.allSatisfy { $0.idempotencyKey == nil })
  }

  @Test("endpoint log streaming enforces the generated request and response bounds")
  func endpointLogStreamingBounds() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [
        Data(repeating: 1, count: Int(EndpointLogStreamLimitsV1.outerIngressBytes) + 1),
      ])
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))

    await #expect(throws: AgentHTTPTransportError.requestTooLarge) {
      _ = try await transport.endpointLogBatch(
        body: Data(repeating: 0, count: Int(EndpointLogStreamLimitsV1.outerIngressBytes) + 1),
        credential: credential
      )
    }
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await transport.endpointLogStreamConfiguration(credential: credential)
    }
  }

  @Test("user-origin command telemetry and status use their frozen authenticated routes")
  func userOriginCommandAnalyticsWireContract() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 204, headers: [:], bodyChunks: []))
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))
    let telemetry = Data(#"{"counters":[]}"#.utf8)
    let status = Data(#"{"status":"available"}"#.utf8)

    _ = try await transport.userOriginCommandAnalytics(body: telemetry, credential: credential)
    _ = try await transport.userOriginCommandAnalyticsStatus(body: status, credential: credential)

    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.map(\.method) == ["POST", "PUT"])
    #expect(requests.map(\.path) == ["/agent/v1/command-analytics/user-origin", "/agent/v1/command-analytics/user-origin/status"])
    #expect(requests.map(\.body) == [telemetry, status])
  }

  @Test("user-origin reporter closes only the two empty response outcomes")
  func userOriginReporterOutcomes() async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let clock = UserOriginTestClock()
    let recorder = BrewCommandTelemetryRecorder.userOrigin(
      directory: directory,
      now: { clock.now() }
    )
    let sessions = UserOriginTestSessions()
    let disabledTransport = UserOriginTestTransport(statusCodes: [409], telemetryCodes: [])
    var client = BrewCommandUserOriginReportClient(
      recorder: recorder,
      sessionAcquirer: sessions,
      transport: disabledTransport
    )
    let disabledOutcome = await client.reportBestEffort(status: .available)
    #expect(disabledOutcome == .ownerDisabled)

    recorder.record(observation: .init(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    ))
    let diagnosticBody = try JSONEncoder().encode(recorder.snapshot())
    _ = try BrewCommandTelemetryProtocolV1.decode(diagnosticBody)
    let acceptedTransport = UserOriginTestTransport(statusCodes: [204], telemetryCodes: [204])
    client = BrewCommandUserOriginReportClient(
      recorder: recorder,
      sessionAcquirer: sessions,
      transport: acceptedTransport
    )
    let acceptedOutcome = await client.reportBestEffort(status: .available)
    #expect(acceptedOutcome == .accepted)
    #expect(recorder.snapshot().counters.isEmpty)

    recorder.record(observation: .init(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    ))
    _ = try BrewCommandTelemetryProtocolV1.decode(JSONEncoder().encode(recorder.snapshot()))
    let failedTransport = UserOriginTestTransport(statusCodes: [204], telemetryCodes: [500])
    client = BrewCommandUserOriginReportClient(
      recorder: recorder,
      sessionAcquirer: sessions,
      transport: failedTransport
    )
    let failedOutcome = await client.reportBestEffort(status: .available)
    #expect(failedOutcome == nil)
    #expect(recorder.snapshot().counters.first?.invocationCount == 1)

    let rejectedTransport = UserOriginTestTransport(statusCodes: [204], telemetryCodes: [409])
    client = BrewCommandUserOriginReportClient(
      recorder: recorder,
      sessionAcquirer: sessions,
      transport: rejectedTransport
    )
    let rejectedOutcome = await client.reportBestEffort(status: .available)
    #expect(rejectedOutcome == .ownerDisabled)
    #expect(recorder.snapshot().counters.first?.invocationCount == 1)
  }

  @Test("an accepted user-origin report preserves observations recorded in flight")
  func userOriginReporterPreservesConcurrentObservations() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let clock = UserOriginTestClock()
    let recorder = BrewCommandTelemetryRecorder.userOrigin(
      directory: directory,
      now: { clock.now() }
    )
    let observation = BrewCommandObservationV1(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    )
    recorder.record(observation: observation)
    let transport = InFlightRecordingUserOriginTestTransport(
      recorder: recorder,
      observation: observation
    )
    let client = BrewCommandUserOriginReportClient(
      recorder: recorder,
      sessionAcquirer: UserOriginTestSessions(),
      transport: transport
    )

    let outcome = await client.reportBestEffort(status: .available)
    #expect(outcome == .accepted)
    #expect(recorder.snapshot().counters.first?.invocationCount == 1)
  }

  @Test("endpoint-secret delivery uses the exact query-only GET and value-free receipt POST")
  func endpointSecretWireContract() async throws {
    let digest = Self.digest
    let delivery = EndpointSecretDeliveryV1(
      operationId: "10000000-0000-4000-8000-000000000001",
      deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
      offerDigest: digest,
      deliveryId: "30000000-0000-4000-8000-000000000001",
      bindings: [
        .init(
          secretId: "40000000-0000-4000-8000-000000000001",
          revisionId: "50000000-0000-4000-8000-000000000001",
          environmentVariableName: "BREWMDM_SYNTHETIC_TEST_VALUE",
          wrappedValue: "__BREWMDM_SYNTHETIC_SECRET_MARKER__"
        ),
      ]
    )
    let receipt = EndpointSecretReceiptV1(
      operationId: delivery.operationId,
      deliveryAttemptId: delivery.deliveryAttemptId,
      offerDigest: delivery.offerDigest,
      deliveryId: delivery.deliveryId,
      bindings: delivery.bindings.map {
        .init(
          secretId: $0.secretId,
          revisionId: $0.revisionId,
          environmentVariableName: $0.environmentVariableName
        )
      },
      acceptedAt: 10
    )
    let deliveryBytes = try JSONEncoder().encode(delivery)
    let receiptBytes = try JSONEncoder().encode(receipt)
    let headers = ["Content-Type": "application/json", "Cache-Control": "no-store"]
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, headers: headers, bodyChunks: [deliveryBytes]),
      plansByRequestBody: [
        receiptBytes: .http(statusCode: 200, headers: headers, bodyChunks: [receiptBytes]),
      ]
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))

    _ = try await transport.endpointSecretDelivery(
      operationID: delivery.operationId,
      deliveryAttemptID: delivery.deliveryAttemptId,
      offerDigest: digest,
      credential: credential
    )
    _ = try await transport.endpointSecretReceipt(receiptBytes, credential: credential)

    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.map(\.method) == ["GET", "POST"])
    #expect(requests.map(\.path) == Array(repeating: "/api/v1/agent/endpoint-secrets", count: 2))
    #expect(requests[0].query == "operationId=10000000-0000-4000-8000-000000000001&deliveryAttemptId=20000000-0000-4000-8000-000000000001&offerDigest=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
    #expect(requests[0].contentType == nil)
    #expect(requests[0].body.isEmpty)
    #expect(requests[1].query == nil)
    #expect(requests[1].contentType == "application/json")
    #expect(requests.allSatisfy { $0.contentEncoding == nil && $0.idempotencyKey == nil })
  }

  @Test("candidate licence evidence uses the frozen authenticated ingestion route")
  func candidateLicenceEvidenceWireContract() async throws {
    let candidate = InstallCandidatePackageReferenceV1(
      kind: .formula,
      identity: "homebrew/core/example"
    )
    let evidence = InstallCandidateLicenceEvidenceV1(
      observationId: "50000000-0000-4000-8000-000000000001",
      collectedAt: "2026-08-12T01:02:03.000Z",
      candidate: candidate,
      closureComplete: true,
      packages: [
        .init(
          package: candidate,
          direct: true,
          closureDepth: 0,
          licenceExpression: "MIT"
        ),
      ]
    )
    let body = try JSONEncoder().encode(evidence)
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(
        statusCode: 200,
        headers: ["Content-Type": "application/json", "Cache-Control": "no-store"],
        bodyChunks: [Data("{}".utf8)]
      )
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))

    try await transport.reportInstallCandidateLicenceEvidence(body, credential: credential)

    let request = try #require(AgentHTTPStubURLProtocol.capturedRequests().first)
    #expect(request.method == "POST")
    #expect(request.path == "/api/v1/agent/install-candidate-licence-evidence")
    #expect(request.query == nil)
    #expect(request.body == body)
  }

  @Test("origin validation accepts only an exact HTTPS origin")
  func originValidation() throws {
    _ = try URLSessionAgentHTTPTransport(baseOrigin: #require(URL(string: "https://brewmdm.uk")))
    _ = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://brewmdm.uk:8443")))

    for invalid in [
      "http://brewmdm.uk",
      "https://brewmdm.uk/agent",
      "https://brewmdm.uk/?query=true",
      "https://brewmdm.uk/#fragment",
      "https://user@brewmdm.uk",
      "https://user:password@brewmdm.uk",
      "https:///missing-host",
    ] {
      #expect(throws: AgentHTTPTransportError.invalidOrigin) {
        _ = try URLSessionAgentHTTPTransport(baseOrigin: #require(URL(string: invalid)))
      }
    }
  }

  @Test("ephemeral configuration disables ambient cache cookie and credential state")
  func ephemeralConfiguration() {
    let configuration = URLSessionAgentHTTPTransport.makeConfiguration(
      protocolClasses: [AgentHTTPStubURLProtocol.self]
    )

    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(configuration.urlCache == nil)
    #expect(configuration.httpCookieStorage == nil)
    #expect(configuration.httpShouldSetCookies == false)
    #expect(configuration.httpCookieAcceptPolicy == .never)
    #expect(configuration.urlCredentialStorage == nil)
    #expect(configuration.connectionProxyDictionary == nil)
    #expect(configuration.timeoutIntervalForRequest == 30)
    #expect(configuration.timeoutIntervalForResource == 60)
    #expect(configuration.protocolClasses?.count == 1)
  }

  @Test("signed package requests stay separate from Homebrew and carry the replay key")
  func managedCatalogueRoutes() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: [Data()]))
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))
    let key = "44444444-4444-4444-8444-444444444444"
    let body = Data("{}".utf8)
    _ = try await transport.managedCatalogueQuery(body: body, credential: credential)
    _ = try await transport.managedCatalogueRequest(body: body, idempotencyKey: key, credential: credential)
    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.map(\.method) == ["POST", "POST"])
    #expect(requests.map(\.path) == ["/agent/v1/catalogue/managed-items/query", "/agent/v1/catalogue/managed-items/requests"])
    #expect(requests.map(\.idempotencyKey) == [nil, key])
    #expect(requests.map(\.authorization) == Array(repeating: "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", count: 2))
  }

  @Test("operations emit only their fixed method path body and authority headers")
  func fixedOperations() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [Data("response".utf8)])
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))

    _ = try await transport.challenge(body: Data("challenge".utf8))
    _ = try await transport.session(
      body: Data("session".utf8),
      idempotencyKey: "fresh-idempotency-key"
    )
    _ = try await transport.inventory(body: Data("inventory".utf8), credential: credential)
    _ = try await transport.containment(body: Data("containment".utf8), credential: credential)
    _ = try await transport.catalogue(body: Data("catalogue".utf8), credential: credential)
    _ = try await transport.catalogueRequest(
      body: Data("catalogue-request".utf8),
      idempotencyKey: "catalogue-request-idempotency",
      credential: credential
    )
    _ = try await transport.catalogueSelfInstall(
      body: Data("self-install".utf8),
      idempotencyKey: "self-install-idempotency",
      credential: credential
    )
    _ = try await transport.policyTrustBootstrap(credential: credential)
    _ = try await transport.effectivePolicy(credential: credential)

    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.count == 9)
    #expect(
      requests.map(\.method)
        == ["POST", "POST", "POST", "POST", "POST", "POST", "POST", "POST", "GET"])
    #expect(
      requests.map(\.path) == [
        "/agent/v1/authentication/challenges",
        "/agent/v1/authentication/session",
        "/agent/v1/inventory/homebrew/snapshots",
        "/agent/v1/policy/homebrew/containment-reports",
        "/agent/v1/catalogue/query",
        "/agent/v1/catalogue/requests",
        "/agent/v1/catalogue/self-installs",
        "/agent/v1/policy/trust-bootstrap",
        "/agent/v1/policy/effective",
      ])
    #expect(
      requests.map(\.contentType)
        == [
          "application/json", "application/json", "application/json", "application/json",
          "application/json", "application/json", "application/json", nil, nil,
        ])
    #expect(requests.map(\.contentEncoding) == Array(repeating: nil, count: 9))
    #expect(
      requests.map(\.idempotencyKey)
        == [
          nil, "fresh-idempotency-key", nil, nil, nil, "catalogue-request-idempotency",
          "self-install-idempotency", nil, nil,
        ])
    #expect(
      requests.map(\.authorization) == [
        nil,
        nil,
        "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
        "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
        "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
        "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
        "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
        "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
        "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
      ])
    #expect(requests.map(\.timeout) == Array(repeating: 30, count: 9))
    #expect(
      requests.map(\.body) == [
        Data("challenge".utf8),
        Data("session".utf8),
        Data("inventory".utf8),
        Data("containment".utf8),
        Data("catalogue".utf8),
        Data("catalogue-request".utf8),
        Data("self-install".utf8),
        Data(),
        Data(),
      ])
  }

  @Test("requests that refuse a Content-Encoding reply ask for an identity reply")
  func requestsAskForIdentityEncoding() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [Data("response".utf8)])
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))

    _ = try await transport.challenge(body: Data("challenge".utf8))
    _ = try await transport.inventory(body: Data("inventory".utf8), credential: credential)
    _ = try await transport.effectivePolicy(credential: credential)
    _ = try await transport.companionNotices(body: Data("{}".utf8), credential: credential)

    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.count == 4)
    #expect(requests.map(\.acceptEncoding) == Array(repeating: "identity", count: 4))
  }

  @Test("remote operation transport uses fixed authenticated routes and timeouts")
  func remoteOperationRoutes() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [Data("receipt".utf8)])
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 9, count: 32))
    let acknowledgement = try acknowledgementBytes()
    let start = try startBytes()
    let output = try outputChunkBytes()
    let result = try resultBytes()
    let failure = try failureBytes()

    #expect(try await transport.longPollOperationOffer(credential: credential) == Data("receipt".utf8))
    _ = try await transport.acknowledgeOperation(body: acknowledgement, credential: credential)
    _ = try await transport.startOperation(body: start, credential: credential)
    _ = try await transport.sendOperationOutputChunk(body: output, credential: credential)
    _ = try await transport.sendOperationResult(body: result, credential: credential)
    _ = try await transport.sendOperationFailure(body: failure, credential: credential)

    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.map(\.method) == ["POST", "POST", "POST", "POST", "POST", "POST"])
    #expect(requests.map(\.path) == [
      "/agent/v1/operations/poll",
      "/agent/v1/operations/10000000-0000-4000-8000-000000000001/acknowledgements",
      "/agent/v1/operations/10000000-0000-4000-8000-000000000001/starts",
      "/agent/v1/operations/10000000-0000-4000-8000-000000000001/output-chunks",
      "/agent/v1/operations/10000000-0000-4000-8000-000000000001/results",
      "/agent/v1/operations/10000000-0000-4000-8000-000000000001/failures",
    ])
    #expect(requests.map(\.contentType) == [nil, "application/json", "application/json", "application/json", "application/json", "application/json"])
    #expect(requests.map(\.body) == [Data(), acknowledgement, start, output, result, failure])
    #expect(requests.map(\.authorization) == Array(repeating: "Bearer CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk", count: 6))
    #expect(requests.map(\.timeout) == [30, 120, 120, 120, 120, 120])
  }

  @Test("an operation poll records the output categories the server names")
  func operationPollRecordsNamedOutputCategories() async throws {
    defer { AgentHTTPStubURLProtocol.reset() }
    var transport = try makeTransport()
    let server = ServerOutputCategories()
    transport.serverOutputCategories = server
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 8, count: 32))

    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(
        statusCode: 204,
        headers: ["BrewMDM-Output-Categories": "failure-missing-bottle"], bodyChunks: []))
    _ = try await transport.longPollOperationOffer(credential: credential)
    #expect(server.names("failure-missing-bottle"))

    // A server that stops naming it, for example after a downgrade, is believed.
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 204, bodyChunks: []))
    _ = try await transport.longPollOperationOffer(credential: credential)
    #expect(!server.names("failure-missing-bottle"))
  }

  @Test("an offer taken from the stream records the categories its upgrade named")
  func operationStreamRecordsNamedOutputCategories() async throws {
    var transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://brewmdm.uk")),
      protocolClasses: [AgentHTTPStubURLProtocol.self],
      webSocketConnectionFactory: { _, _, _ in NamedCategoriesWebSocket() })
    let server = ServerOutputCategories()
    transport.serverOutputCategories = server

    _ = try await transport.webSocketOperationOffer(
      credential: DeviceSessionCredential(bytes: Data(repeating: 8, count: 32)))

    #expect(server.names("failure-missing-bottle"))
  }

  @Test("remote operation transport accepts only a bounded 200 offer or 204 empty")
  func remoteOperationPollResponses() async throws {
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 8, count: 32))
    let atLimit = Data(repeating: 1, count: Int(OperationTransportLimitsV1.offerIngressBytes))

    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 204, bodyChunks: []))
    #expect(try await transport.longPollOperationOffer(credential: credential) == nil)

    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: [atLimit]))
    #expect(try await transport.longPollOperationOffer(credential: credential) == atLimit)

    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [atLimit, Data([2])])
    )
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await transport.longPollOperationOffer(credential: credential)
    }

    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 202, bodyChunks: []))
    await #expect(throws: AgentHTTPTransportError.invalidResponse) {
      _ = try await transport.longPollOperationOffer(credential: credential)
    }

    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 401, bodyChunks: []))
    await #expect(throws: AgentOperationAuthenticationError.unauthorized) {
      _ = try await transport.longPollOperationOffer(credential: credential)
    }
  }

  @Test("command offer transport accepts the frozen 204 empty response")
  func commandOfferEmptyResponse() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 204, bodyChunks: []))
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 7, count: 32))

    #expect(try await transport.commandOffer(credential: credential) == nil)
    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.count == 1)
    let request = try #require(requests.first)
    #expect(request.method == "GET")
    #expect(request.path == "/api/v1/agent/commands")
    #expect(request.body.isEmpty)
  }

  @Test("only a bounded non-cacheable signed grant answers the mirror admission POST")
  func mirrorAdmissionResponseEnvelope() async throws {
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://control.example.invalid")),
      protocolClasses: [AgentHTTPStubURLProtocol.self]
    )
    let credential = try DeviceSessionCredential(bytes: Data(0...31))
    let offerRequest = try HomebrewMirrorArtefactAdmissionProtocolV1.encode(HomebrewMirrorArtefactOfferRequestV1(
      schemaId: HomebrewMirrorArtefactAdmissionV1Schema.offerRequestID,
      protocolVersion: 1,
      operationId: "10000000-0000-4000-8000-000000000001",
      deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
      offerDigest: Self.digest,
      bottleTag: "arm64_tahoe"
    ))
    let offer = try mirrorOfferResponseBytes()
    let headers = ["Cache-Control": "no-store", "Content-Type": "application/json"]
    let path = "/agent/v1/homebrew-mirror-artefact-admission-grants"
    // Transport checks the wire shape only. Authentication of the signature
    // belongs to the offline verifier, tested at the mutation boundary.
    let grant = HomebrewMirrorArtefactAdmissionGrantV1(
      schemaId: HomebrewMirrorArtefactAdmissionGrantV1Schema.grantID, protocolVersion: 1,
      grantId: "90000000-0000-4000-8000-000000000001",
      instanceId: "80000000-0000-4000-8000-000000000001",
      deviceId: "70000000-0000-4000-8000-000000000001",
      operationId: "10000000-0000-4000-8000-000000000001",
      deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
      offerDigest: Self.digest, operation: "install",
      materialisationJobId: "30000000-0000-4000-8000-000000000001", materialisationJobDigest: Self.digest,
      assignmentId: "40000000-0000-4000-8000-000000000001", assignmentRevision: 1, assignmentDigest: Self.digest,
      materialisationPlanId: "50000000-0000-4000-8000-000000000001", materialisationPlanDigest: Self.digest,
      formulaName: "homebrew/core/wget", bottleTag: "arm64_tahoe", artefactSha256: String(repeating: "a", count: 64),
      mirrorUrl: "https://artefacts.example.invalid/bottles/wget.tar.gz",
      signingKeyEpoch: 1, issuedAt: 1_800_000_000, expiresAt: 1_800_000_050,
      signature: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 1, count: 64))
    )
    let grantBody = try HomebrewMirrorArtefactAdmissionGrantProtocolV1.encode(grant)
    AgentHTTPStubURLProtocol.reset(plansByRequestBody: [
      offerRequest: .http(statusCode: 200, headers: headers, bodyChunks: [offer]),
      offer: .http(statusCode: 200, headers: headers, bodyChunks: [grantBody]),
    ])

    let offeredBytes = try #require(try await transport.mirrorArtefactOffer(offerRequest, credential: credential))
    #expect(try await transport.mirrorArtefactAdmission(offeredBytes, credential: credential) == grant)
    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.map(\.path) == ["/agent/v1/homebrew-mirror-artefact-offers", path])
    #expect(requests.map(\.method) == ["POST", "POST"])
    #expect(requests.map(\.body) == [offerRequest, offer])

    for status in [204, 404] {
      AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: status, headers: headers, bodyChunks: []))
      await #expect(throws: AgentHTTPTransportError.invalidResponse) {
        _ = try await transport.mirrorArtefactAdmission(offeredBytes, credential: credential)
      }
      #expect(AgentHTTPStubURLProtocol.capturedRequests().map(\.path) == [path])
    }
    let invalidHeaders = [
      ["Content-Type": "application/json"],
      ["Cache-Control": "no-store", "Content-Type": "text/plain"],
      headers.merging(["Content-Encoding": "identity"]) { _, right in right },
    ]
    for responseHeaders in invalidHeaders {
      AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, headers: responseHeaders, bodyChunks: [grantBody]))
      await #expect(throws: AgentHTTPTransportError.invalidResponse) {
        _ = try await transport.mirrorArtefactAdmission(offeredBytes, credential: credential)
      }
      #expect(AgentHTTPStubURLProtocol.capturedRequests().map(\.path) == [path])
    }
    for body in [Data(), Data("{}".utf8)] {
      AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, headers: headers, bodyChunks: [body]))
      await #expect(throws: HomebrewMirrorArtefactAdmissionGrantProtocolError.invalidEnvelope) {
        _ = try await transport.mirrorArtefactAdmission(offeredBytes, credential: credential)
      }
      #expect(AgentHTTPStubURLProtocol.capturedRequests().map(\.path) == [path])
    }
    let oversized = Data(repeating: 0x20, count: Int(HomebrewMirrorArtefactAdmissionGrantLimitsV1.ingressBytes) + 1)
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, headers: headers, bodyChunks: [oversized]))
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await transport.mirrorArtefactAdmission(offeredBytes, credential: credential)
    }
    #expect(AgentHTTPStubURLProtocol.capturedRequests().map(\.path) == [path])

    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 409, headers: headers, bodyChunks: []))
    #expect(try await transport.mirrorArtefactAdmission(offeredBytes, credential: credential) == nil)
    #expect(AgentHTTPStubURLProtocol.capturedRequests().map(\.path) == [path])
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 401, headers: headers, bodyChunks: []))
    await #expect(throws: AgentOperationAuthenticationError.unauthorized) {
      _ = try await transport.mirrorArtefactAdmission(offeredBytes, credential: credential)
    }
    #expect(AgentHTTPStubURLProtocol.capturedRequests().map(\.path) == [path])
  }

  @Test("remote operation poll cancellation stops the request with a fixed error")
  func remoteOperationPollCancellation() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .blockUntilStopped)
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 4, count: 32))
    let task = Task {
      try await transport.longPollOperationOffer(credential: credential)
    }
    while AgentHTTPStubURLProtocol.capturedRequests().isEmpty {
      await Task.yield()
    }
    task.cancel()

    do {
      _ = try await task.value
      Issue.record("expected cancellation")
    } catch {
      #expect(error as? AgentHTTPTransportError == .cancelled)
      #expect(String(describing: error) == "cancelled")
    }
    await AgentHTTPStubURLProtocol.waitForStop()
    #expect(AgentHTTPStubURLProtocol.stopCount() == 1)
  }

  @Test("operation stream uses only the fixed authenticated WebSocket request")
  func operationStreamRequest() async throws {
    let connection = AgentWebSocketStubConnection(plan: .message(.string("offer")))
    let factory = AgentWebSocketStubFactory(connection: connection)
    let transport = try makeWebSocketTransport(
      factory: factory,
      baseOrigin: "https://brewmdm.uk:8443"
    )
    let credential = try DeviceSessionCredential(bytes: Data((0...31).map(UInt8.init)))

    #expect(
      try await transport.webSocketOperationOffer(credential: credential) == Data("offer".utf8)
    )

    let creation = try #require(factory.creation())
    #expect(creation.method == "GET")
    #expect(creation.scheme == "wss")
    #expect(creation.host == "brewmdm.uk")
    #expect(creation.port == 8443)
    #expect(creation.path == "/agent/v1/operations/stream")
    #expect(creation.query == nil)
    #expect(
      creation.authorization == "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    )
    #expect(creation.contentType == nil)
    #expect(creation.contentEncoding == nil)
    #expect(creation.cookie == nil)
    #expect(creation.webSocketExtensions == nil)
    #expect(creation.body == nil)
    #expect(
      creation.maximumMessageSize == Int(OperationTransportLimitsV1.offerIngressBytes)
    )
    #expect(creation.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(creation.hasURLCache == false)
    #expect(creation.hasCookieStorage == false)
    #expect(creation.shouldSetCookies == false)
    #expect(creation.cookieAcceptPolicy == .never)
    #expect(creation.hasCredentialStorage == false)
    #expect(creation.protocolClassCount == 0)

    let closure = connection.closeSnapshot()
    #expect(closure.count == 1)
    #expect(closure.code == .normalClosure)
    #expect(closure.cancelPendingTasks == false)
  }

  @Test("operation stream accepts only a protocol-bounded text frame")
  func operationStreamFrames() async throws {
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 8, count: 32))
    let limit = Int(OperationTransportLimitsV1.offerIngressBytes)
    let textAtLimit = String(repeating: "a", count: limit)

    let accepted = AgentWebSocketStubConnection(plan: .message(.string(textAtLimit)))
    let acceptedTransport = try makeWebSocketTransport(
      factory: AgentWebSocketStubFactory(connection: accepted)
    )
    #expect(
      try await acceptedTransport.webSocketOperationOffer(credential: credential)
        == Data(textAtLimit.utf8)
    )
    #expect(accepted.closeSnapshot().code == .normalClosure)

    let binary = AgentWebSocketStubConnection(plan: .message(.data(Data("offer".utf8))))
    let binaryTransport = try makeWebSocketTransport(
      factory: AgentWebSocketStubFactory(connection: binary)
    )
    await #expect(throws: AgentHTTPTransportError.invalidResponse) {
      _ = try await binaryTransport.webSocketOperationOffer(credential: credential)
    }
    #expect(binary.closeSnapshot().code == .unsupportedData)

    let oversized = AgentWebSocketStubConnection(
      plan: .message(.string(String(repeating: "b", count: limit + 1)))
    )
    let oversizedTransport = try makeWebSocketTransport(
      factory: AgentWebSocketStubFactory(connection: oversized)
    )
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await oversizedTransport.webSocketOperationOffer(credential: credential)
    }
    #expect(oversized.closeSnapshot().code == .messageTooBig)
  }

  @Test("operation stream handshake and framing failures fail closed without reflecting details")
  func operationStreamFailures() async throws {
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 3, count: 32))

    for failureKind in ["redirect", "non-101", "authentication", "malformed-frame"] {
      let connection = AgentWebSocketStubConnection(
        plan: .invalidResponse
      )
      let transport = try makeWebSocketTransport(
        factory: AgentWebSocketStubFactory(connection: connection)
      )

      do {
        _ = try await transport.webSocketOperationOffer(credential: credential)
        Issue.record("expected \(failureKind) to fail closed")
      } catch {
        #expect(error as? AgentHTTPTransportError == .invalidResponse)
      }
      let closure = connection.closeSnapshot()
      #expect(closure.count == 1)
      #expect(closure.code == .protocolError)
      #expect(closure.cancelPendingTasks == true)
    }

    let unauthorized = AgentWebSocketStubConnection(plan: .unauthorized)
    let unauthorizedTransport = try makeWebSocketTransport(
      factory: AgentWebSocketStubFactory(connection: unauthorized)
    )
    await #expect(throws: AgentOperationAuthenticationError.unauthorized) {
      _ = try await unauthorizedTransport.webSocketOperationOffer(credential: credential)
    }
    #expect(unauthorized.closeSnapshot().code == .protocolError)

    let secret = "connection-server-secret"
    let unavailable = AgentWebSocketStubConnection(
      plan: .failure(AgentWebSocketStubFailure(secret: secret))
    )
    let unavailableTransport = try makeWebSocketTransport(
      factory: AgentWebSocketStubFactory(connection: unavailable)
    )
    do {
      _ = try await unavailableTransport.webSocketOperationOffer(credential: credential)
      Issue.record("expected connection failure")
    } catch {
      #expect(error as? AgentHTTPTransportError == .transportFailed)
      #expect(!String(describing: error).contains(secret))
      #expect(!String(reflecting: error).contains(secret))
    }
  }

  @Test("operation stream cancellation closes and invalidates the in-flight socket")
  func operationStreamCancellation() async throws {
    let connection = AgentWebSocketStubConnection(plan: .blockUntilClosed)
    let factory = AgentWebSocketStubFactory(connection: connection)
    let transport = try makeWebSocketTransport(factory: factory)
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 4, count: 32))
    let task = Task {
      try await transport.webSocketOperationOffer(credential: credential)
    }
    await connection.waitForReceive()
    task.cancel()

    do {
      _ = try await task.value
      Issue.record("expected cancellation")
    } catch {
      #expect(error as? AgentHTTPTransportError == .cancelled)
      #expect(String(describing: error) == "cancelled")
    }
    let closure = connection.closeSnapshot()
    #expect(closure.count == 1)
    #expect(closure.code == .goingAway)
    #expect(closure.cancelPendingTasks == true)
  }

  @Test("production WebSocket close cancels the Foundation task and invalidates pending session work")
  func foundationWebSocketCloseCancelsPendingSessionWork() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .blockUntilStopped)
    defer { AgentHTTPStubURLProtocol.reset() }
    let observer = AgentSessionCloseObserver()
    let session = URLSession(
      configuration: URLSessionAgentHTTPTransport.makeConfiguration(
        protocolClasses: [AgentHTTPStubURLProtocol.self]
      ),
      delegate: observer,
      delegateQueue: nil
    )
    let task = session.webSocketTask(
      with: try #require(URL(string: "wss://brewmdm.uk/agent/v1/operations/stream"))
    )
    let connection = FoundationAgentWebSocketConnection(
      session: session,
      task: task,
      delegate: AgentWebSocketHandshakeDelegate(),
      receiveMessage: { try await task.receive() }
    )
    let pending = session.dataTask(
      with: try #require(URL(string: "https://brewmdm.uk/pending-session-work"))
    )
    pending.resume()
    await AgentHTTPStubURLProtocol.waitForStart()

    connection.close(with: .goingAway, cancelPendingTasks: true)

    await AgentHTTPStubURLProtocol.waitForStop()
    #expect(
      await observer.waitForCompletion(of: pending)
        == .failed(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
    )
    await observer.waitForInvalidation()
    #expect(await session.tasks().isEmpty)
  }

  @Test("non-cancelling production WebSocket close finishes pending session work")
  func foundationWebSocketCloseFinishesPendingSessionWork() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .blockUntilReleased)
    defer { AgentHTTPStubURLProtocol.reset() }
    let observer = AgentSessionCloseObserver()
    let session = URLSession(
      configuration: URLSessionAgentHTTPTransport.makeConfiguration(
        protocolClasses: [AgentHTTPStubURLProtocol.self]
      ),
      delegate: observer,
      delegateQueue: nil
    )
    let task = session.webSocketTask(
      with: try #require(URL(string: "wss://brewmdm.uk/agent/v1/operations/stream"))
    )
    let connection = FoundationAgentWebSocketConnection(
      session: session,
      task: task,
      delegate: AgentWebSocketHandshakeDelegate(),
      receiveMessage: { try await task.receive() }
    )
    let pending = session.dataTask(
      with: try #require(URL(string: "https://brewmdm.uk/pending-session-work"))
    )
    pending.resume()
    await AgentHTTPStubURLProtocol.waitForStart()

    connection.close(with: .normalClosure, cancelPendingTasks: false)

    AgentHTTPStubURLProtocol.releaseBlockedRequests()
    #expect(await observer.waitForCompletion(of: pending) == .succeeded)
    await observer.waitForInvalidation()
    #expect(await session.tasks().isEmpty)
  }

  @Test("operation stream denies ambient authentication except server trust evaluation")
  func operationStreamAuthenticationDisposition() {
    #expect(
      AgentWebSocketHandshakeDelegate.authenticationDisposition(
        for: NSURLAuthenticationMethodServerTrust
      ) == .performDefaultHandling
    )
    for method in [
      NSURLAuthenticationMethodHTTPBasic,
      NSURLAuthenticationMethodHTTPDigest,
      NSURLAuthenticationMethodClientCertificate,
      NSURLAuthenticationMethodNTLM,
    ] {
      #expect(
        AgentWebSocketHandshakeDelegate.authenticationDisposition(for: method)
          == .cancelAuthenticationChallenge
      )
    }
  }

  @Test("operation stream retains a native authentication rejection as unauthorized")
  func operationStreamAuthenticationRejectionIsUnauthorized() throws {
    let delegate = AgentWebSocketHandshakeDelegate()
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let streamURL = try #require(
      URL(string: "https://brewmdm.uk/agent/v1/operations/stream")
    )
    let task = session.dataTask(with: streamURL)
    let unauthorizedResponse = try #require(HTTPURLResponse(
      url: streamURL,
      statusCode: 401,
      httpVersion: "HTTP/1.1",
      headerFields: nil
    ))
    let challenge = URLAuthenticationChallenge(
      protectionSpace: URLProtectionSpace(
        host: "brewmdm.uk",
        port: 443,
        protocol: "https",
        realm: "operation-stream",
        authenticationMethod: NSURLAuthenticationMethodHTTPBasic
      ),
      proposedCredential: nil,
      previousFailureCount: 0,
      failureResponse: unauthorizedResponse,
      error: nil,
      sender: AgentAuthenticationChallengeSender()
    )
    let disposition = Mutex<URLSession.AuthChallengeDisposition?>(nil)

    delegate.urlSession(session, task: task, didReceive: challenge) { value, _ in
      disposition.withLock { $0 = value }
    }

    #expect(disposition.withLock { $0 } == .cancelAuthenticationChallenge)
    #expect(
      delegate.receiveFailureDisposition(
        httpStatusCode: nil,
        closeCode: .invalid,
        error: URLError(.userAuthenticationRequired)
      ) == .unauthorized
    )
    let responseDelegate = AgentWebSocketHandshakeDelegate()
    #expect(
      responseDelegate.receiveFailureDisposition(
        httpStatusCode: 401,
        closeCode: .invalid,
        error: URLError(.badServerResponse)
      ) == .unauthorized
    )
    let unsupportedChallengeDelegate = AgentWebSocketHandshakeDelegate()
    unsupportedChallengeDelegate.urlSession(
      session,
      task: task,
      didReceive: URLAuthenticationChallenge(
        protectionSpace: challenge.protectionSpace,
        proposedCredential: nil,
        previousFailureCount: 0,
        failureResponse: nil,
        error: nil,
        sender: AgentAuthenticationChallengeSender()
      )
    ) { _, _ in }
    #expect(
      unsupportedChallengeDelegate.receiveFailureDisposition(
        httpStatusCode: nil,
        closeCode: .invalid,
        error: URLError(.userAuthenticationRequired)
      ) == .invalidResponse
    )
  }

  @Test("operation stream permits fallback only for a concrete native availability failure")
  func operationStreamPostOpenAvailabilityFailureIsTransportFailure() async throws {
    let delegate = AgentWebSocketHandshakeDelegate()
    let session = URLSession(
      configuration: .ephemeral,
      delegate: delegate,
      delegateQueue: nil
    )
    defer { session.invalidateAndCancel() }
    let task = session.webSocketTask(
      with: try #require(URL(string: "wss://brewmdm.uk/agent/v1/operations/stream"))
    )

    delegate.urlSession(session, webSocketTask: task, didOpenWithProtocol: nil)
    let connection = FoundationAgentWebSocketConnection(
      session: session,
      task: task,
      delegate: delegate
    ) {
      throw URLError(.networkConnectionLost)
    }

    await #expect(throws: URLError.self) {
      _ = try await connection.receive()
    }
  }

  @Test("operation stream keeps native local receive failures fail-closed")
  func operationStreamPostOpenLocalReceiveFailureFailsClosed() async throws {
    let delegate = AgentWebSocketHandshakeDelegate()
    let session = URLSession(
      configuration: .ephemeral,
      delegate: delegate,
      delegateQueue: nil
    )
    defer { session.invalidateAndCancel() }
    let task = session.webSocketTask(
      with: try #require(URL(string: "wss://brewmdm.uk/agent/v1/operations/stream"))
    )

    delegate.urlSession(session, webSocketTask: task, didOpenWithProtocol: nil)
    let connection = FoundationAgentWebSocketConnection(
      session: session,
      task: task,
      delegate: delegate
    ) {
      throw NSError(
        domain: "BrewMDMMaximumMessageSize",
        code: 1,
        userInfo: nil
      )
    }

    await #expect(throws: AgentWebSocketConnectionError.self) {
      _ = try await connection.receive()
    }
  }

  @Test("operation stream keeps native TLS receive failures fail-closed")
  func operationStreamPostOpenTLSReceiveFailureFailsClosed() async throws {
    let delegate = AgentWebSocketHandshakeDelegate()
    let session = URLSession(
      configuration: .ephemeral,
      delegate: delegate,
      delegateQueue: nil
    )
    defer { session.invalidateAndCancel() }
    let task = session.webSocketTask(
      with: try #require(URL(string: "wss://brewmdm.uk/agent/v1/operations/stream"))
    )

    delegate.urlSession(session, webSocketTask: task, didOpenWithProtocol: nil)
    let connection = FoundationAgentWebSocketConnection(
      session: session,
      task: task,
      delegate: delegate
    ) {
      throw URLError(.secureConnectionFailed)
    }

    await #expect(throws: AgentWebSocketConnectionError.self) {
      _ = try await connection.receive()
    }
  }

  @Test("operation stream treats a native post-open server restart as transport failure")
  func operationStreamPostOpenServerRestartIsTransportFailure() throws {
    let delegate = AgentWebSocketHandshakeDelegate()
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.webSocketTask(
      with: try #require(URL(string: "wss://brewmdm.uk/agent/v1/operations/stream"))
    )

    delegate.urlSession(session, webSocketTask: task, didOpenWithProtocol: nil)

    #expect(
      delegate.receiveFailureDisposition(
        httpStatusCode: 101,
        closeCode: .goingAway,
        error: NSError(domain: "BrewMDMUnknownReceiveFailure", code: 1)
      ) == .transportFailed
    )
  }

  @Test("operation stream keeps a native post-open protocol close fail-closed")
  func operationStreamPostOpenProtocolCloseFailsClosed() throws {
    let delegate = AgentWebSocketHandshakeDelegate()
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.webSocketTask(
      with: try #require(URL(string: "wss://brewmdm.uk/agent/v1/operations/stream"))
    )

    delegate.urlSession(session, webSocketTask: task, didOpenWithProtocol: nil)

    #expect(
      delegate.receiveFailureDisposition(
        httpStatusCode: 101,
        closeCode: .protocolError,
        error: URLError(.networkConnectionLost)
      ) == .invalidResponse
    )
  }

  @Test("remote operation bodies are bounded and strictly decoded before a route exists")
  func remoteOperationRequestValidation() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: []))
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 6, count: 32))
    let commandLimit = min(
      Int(CommandLimitsV1.ingressBytes), Int(OperationTransportLimitsV1.messageIngressBytes)
    )

    await #expect(throws: AgentHTTPTransportError.invalidRequest) {
      _ = try await transport.acknowledgeOperation(body: Data("{}".utf8), credential: credential)
    }
    let uppercaseOperationID = Data(
      String(decoding: try acknowledgementBytes(), as: UTF8.self)
        .replacingOccurrences(
          of: "10000000-0000-4000-8000-000000000001",
          with: "A0000000-0000-4000-8000-000000000001"
        ).utf8
    )
    await #expect(throws: AgentHTTPTransportError.invalidRequest) {
      _ = try await transport.acknowledgeOperation(body: uppercaseOperationID, credential: credential)
    }
    await #expect(throws: AgentHTTPTransportError.invalidRequest) {
      _ = try await transport.startOperation(
        body: Data(repeating: 0, count: commandLimit), credential: credential)
    }
    await #expect(throws: AgentHTTPTransportError.requestTooLarge) {
      _ = try await transport.sendOperationResult(
        body: Data(repeating: 0, count: commandLimit + 1), credential: credential)
    }
    await #expect(throws: AgentHTTPTransportError.requestTooLarge) {
      _ = try await transport.sendOperationOutputChunk(
        body: Data(repeating: 0, count: Int(OperationOutputLimitsV1.ingressBytes) + 1),
        credential: credential)
    }
    #expect(AgentHTTPStubURLProtocol.capturedRequests().isEmpty)
  }

  @Test("remote operation receipts require bounded 200 responses and fixed errors")
  func remoteOperationReceiptResponses() async throws {
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 5, count: 32))
    let acknowledgement = try acknowledgementBytes()
    let commandLimit = min(
      Int(CommandLimitsV1.ingressBytes), Int(OperationTransportLimitsV1.messageIngressBytes)
    )

    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 201, bodyChunks: []))
    await #expect(throws: AgentHTTPTransportError.invalidResponse) {
      _ = try await transport.acknowledgeOperation(body: acknowledgement, credential: credential)
    }
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 401, bodyChunks: []))
    await #expect(throws: AgentOperationAuthenticationError.unauthorized) {
      _ = try await transport.acknowledgeOperation(body: acknowledgement, credential: credential)
    }
    for status in [400, 409] {
      AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: status, bodyChunks: []))
      await #expect(throws: AgentOperationReportRefusedError.refused) {
        _ = try await transport.acknowledgeOperation(body: acknowledgement, credential: credential)
      }
    }
    for status in [429, 503] {
      AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: status, bodyChunks: []))
      await #expect(throws: AgentHTTPTransportError.invalidResponse) {
        _ = try await transport.acknowledgeOperation(body: acknowledgement, credential: credential)
      }
    }
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 400, bodyChunks: []))
    let commandFailure = try failureBytes()
    await #expect(throws: AgentOperationReportRefusedError.refused) {
      _ = try await transport.sendCommandFailure(body: commandFailure, credential: credential)
    }
    let atLimit = Data(repeating: 3, count: commandLimit)
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: [atLimit]))
    #expect(try await transport.acknowledgeOperation(body: acknowledgement, credential: credential) == atLimit)
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [atLimit, Data([4])])
    )
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await transport.acknowledgeOperation(body: acknowledgement, credential: credential)
    }
  }

  @Test("request bounds reject one byte over the generated control limit locally")
  func requestBounds() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [])
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 7, count: 32))

    _ = try await transport.challenge(
      body: Data(repeating: 0, count: DeviceAuthenticationV2Limits.authenticationIngressBytes)
    )
    await #expect(throws: AgentHTTPTransportError.requestTooLarge) {
      _ = try await transport.challenge(
        body: Data(
          repeating: 0,
          count: DeviceAuthenticationV2Limits.authenticationIngressBytes + 1
        )
      )
    }
    _ = try await transport.inventory(
      body: Data(
        repeating: 0,
        count: HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes
      ), credential: credential)
    await #expect(throws: AgentHTTPTransportError.requestTooLarge) {
      _ = try await transport.inventory(
        body: Data(
          repeating: 0,
          count: HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes + 1
        ),
        credential: credential
      )
    }
    _ = try await transport.containment(
      body: Data(repeating: 0, count: Int(HomebrewContainmentReportV1Limits.ingressBytes)),
      credential: credential
    )
    await #expect(throws: AgentHTTPTransportError.requestTooLarge) {
      _ = try await transport.containment(
        body: Data(
          repeating: 0,
          count: Int(HomebrewContainmentReportV1Limits.ingressBytes) + 1
        ),
        credential: credential
      )
    }

    #expect(AgentHTTPStubURLProtocol.capturedRequests().count == 3)
  }

  @Test("session rejects noncanonical idempotency material before URLSession")
  func idempotencyKeyValidation() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [])
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 7, count: 32))

    for invalid in [
      "a".repeating(15),
      "a".repeating(129),
      "123456789012345 ",
      "123456789012345\t",
      "123456789012345é",
    ] {
      await #expect(throws: AgentHTTPTransportError.invalidRequest) {
        _ = try await transport.session(body: Data(), idempotencyKey: invalid)
      }
      await #expect(throws: AgentHTTPTransportError.invalidRequest) {
        _ = try await transport.catalogueRequest(
          body: Data(), idempotencyKey: invalid, credential: credential)
      }
      await #expect(throws: AgentHTTPTransportError.invalidRequest) {
        _ = try await transport.catalogueSelfInstall(
          body: Data(), idempotencyKey: invalid, credential: credential)
      }
    }
    #expect(AgentHTTPStubURLProtocol.capturedRequests().isEmpty)
  }

  @Test("response capture accepts the generated limit and rejects one byte over it")
  func responseBounds() async throws {
    let bodyAtLimit = Data(
      repeating: 1,
      count: DeviceAuthenticationV2Limits.authenticationIngressBytes
    )
    AgentHTTPStubURLProtocol.reset(
      plansByRequestBody: [
        Data("at-limit".utf8): .http(statusCode: 200, bodyChunks: [bodyAtLimit]),
        Data("over-limit".utf8): .http(
          statusCode: 200,
          bodyChunks: [bodyAtLimit, Data([2])]
        ),
      ]
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()

    let response = try await transport.challenge(body: Data("at-limit".utf8))
    #expect(response.body == bodyAtLimit)
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await transport.challenge(body: Data("over-limit".utf8))
    }
  }

  @Test("policy responses use the generated effective-policy ingress bound")
  func policyResponseBounds() async throws {
    defer { AgentHTTPStubURLProtocol.reset() }
    let bodyAtLimit = Data(repeating: 1, count: EffectivePolicyV2Generated.outerIngressBytes)
    let credential = try DeviceSessionCredential(bytes: Data(repeating: 7, count: 32))
    let transport = try makeTransport()

    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [bodyAtLimit])
    )
    let response = try await transport.policyTrustBootstrap(credential: credential)
    #expect(response.body == bodyAtLimit)

    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(
        statusCode: 200,
        bodyChunks: [bodyAtLimit, Data([2])]
      )
    )
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await transport.effectivePolicy(credential: credential)
    }
  }

  @Test("response returns only bounded policy inputs")
  func boundedResponse() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(
        statusCode: 503,
        headers: ["Retry-After": "Sun, 03 Aug 2026 16:30:00 GMT", "X-Ignored": "secret"],
        bodyChunks: [Data("fixed-body".utf8)]
      )
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let response = try await makeTransport().challenge(body: Data())

    #expect(response.statusCode == 503)
    #expect(response.retryAfter == "Sun, 03 Aug 2026 16:30:00 GMT")
    #expect(response.body == Data("fixed-body".utf8))
  }

  @Test("redirect delegate returns the original 3xx response without following Location")
  func redirectsAreDenied() async throws {
    let delegate = AgentHTTPRedirectDenyingDelegate()
    let session = URLSession(configuration: .ephemeral)
    let originalURL = try #require(URL(string: "https://brewmdm.uk/original"))
    let redirectURL = try #require(URL(string: "https://attacker.invalid/steal"))
    let task = session.dataTask(with: originalURL)
    let redirectResponse = try #require(
      HTTPURLResponse(
        url: originalURL,
        statusCode: 302,
        httpVersion: "HTTP/1.1",
        headerFields: ["Location": "https://attacker.invalid/steal"]
      )
    )
    let proposed = URLRequest(url: redirectURL)

    let followed = await withCheckedContinuation { continuation in
      delegate.urlSession(
        session,
        task: task,
        willPerformHTTPRedirection: redirectResponse,
        newRequest: proposed
      ) { request in
        continuation.resume(returning: request)
      }
    }

    #expect(followed == nil)

    let webSocketDelegate = AgentWebSocketHandshakeDelegate()
    let webSocketFollowed = await withCheckedContinuation { continuation in
      webSocketDelegate.urlSession(
        session,
        task: task,
        willPerformHTTPRedirection: redirectResponse,
        newRequest: proposed
      ) { request in
        continuation.resume(returning: request)
      }
    }
    #expect(webSocketFollowed == nil)
    session.invalidateAndCancel()
  }

  @Test("copies share HTTP sessions only within a transport and timeout profile")
  func sessionReuse() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 204, bodyChunks: []))
    defer { AgentHTTPStubURLProtocol.reset() }
    let profiles = Mutex<[[TimeInterval]]>([])
    let configure: @Sendable (URLSessionConfiguration) -> Void = { configuration in
      configuration.protocolClasses = [AgentHTTPStubURLProtocol.self]
      profiles.withLock { $0.append([configuration.timeoutIntervalForRequest, configuration.timeoutIntervalForResource]) }
    }
    var transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://agent.example")), configureSession: configure)
    transport.serverOutputCategories = ServerOutputCategories()
    let credential = try DeviceSessionCredential(bytes: Data(0...31))
    for copy in [transport, transport] {
      _ = try await copy.challenge(body: Data())
      _ = try await copy.longPollOperationOffer(credential: credential)
      _ = try await copy.commandOffer(credential: credential)
    }
    let other = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://other.example")), configureSession: configure)
    _ = try await other.challenge(body: Data())

    let poll = TimeInterval(OperationTransportLimitsV1.longPollWaitSeconds + OperationTransportLimitsV1.recoveryPollSeconds)
    let message = TimeInterval(OperationTransportLimitsV1.offerLeaseSeconds)
    let expected: [[TimeInterval]] = [[30, 60], [poll, poll], [message, message], [30, 60]]
    #expect(profiles.withLock { $0 } == expected)
    #expect(AgentHTTPStubURLProtocol.capturedRequests().count == 7)
  }

  @Test("cancellation and oversized replies leave a sibling and the next request on the same session")
  func concurrentCancellation() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 204, bodyChunks: []),
      plansByRequestBody: [
        Data([1]): .blockUntilReleased,
        Data([2]): .blockUntilReleased,
        Data([4]): .http(statusCode: 200, headers: ["Content-Length": "2"], bodyChunks: [Data([1, 2])]),
        Data([5]): .http(statusCode: 200, bodyChunks: [Data([1]), Data([2])]),
      ])
    defer { AgentHTTPStubURLProtocol.reset() }
    let created = Mutex(0)
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://agent.example")),
      configureSession: { configuration in
        configuration.protocolClasses = [AgentHTTPStubURLProtocol.self]
        created.withLock { $0 += 1 }
      })
    let first = Task { try await transport.challenge(body: Data([1])) }
    let second = Task { try await transport.challenge(body: Data([2])) }
    await AgentHTTPStubURLProtocol.waitForStart(count: 2)
    first.cancel()
    await #expect(throws: AgentHTTPTransportError.cancelled) { try await first.value }
    await AgentHTTPStubURLProtocol.waitForStop()
    for body in [Data([4]), Data([5])] {
      await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
        _ = try await transport.send(
          body: body, bodyLimit: 1, responseBodyLimit: 1, path: "/bounded", idempotencyKey: nil, credential: nil)
      }
    }
    AgentHTTPStubURLProtocol.releaseBlockedRequests()
    #expect(try await second.value.statusCode == 200)
    #expect(try await transport.challenge(body: Data([3])).statusCode == 204)
    #expect(created.withLock { $0 } == 1)
  }

  @Test("releasing the HTTP sessions finishes pending work and invalidates the session")
  func httpSessionLifetime() async throws {
    AgentHTTPStubURLProtocol.reset(defaultPlan: .blockUntilReleased)
    defer { AgentHTTPStubURLProtocol.reset() }
    let observer = AgentSessionCloseObserver()
    var owner: AgentHTTPSessions? = AgentHTTPSessions()
    let session = try #require(owner?.session(request: 30, resource: 60) {
      URLSession(
        configuration: URLSessionAgentHTTPTransport.makeConfiguration(protocolClasses: [AgentHTTPStubURLProtocol.self]),
        delegate: observer, delegateQueue: nil)
    })
    let pending = session.dataTask(with: try #require(URL(string: "https://agent.example/pending")))
    pending.resume()
    await AgentHTTPStubURLProtocol.waitForStart()
    owner = nil
    AgentHTTPStubURLProtocol.releaseBlockedRequests()
    #expect(await observer.waitForCompletion(of: pending) == .succeeded)
    await observer.waitForInvalidation()
    #expect(await session.tasks().isEmpty)
  }

  @Test("cancellation cancels the in-flight URLSession task and returns a fixed error")
  func cancellation() async throws {
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()

    for _ in 0..<25 {
      AgentHTTPStubURLProtocol.reset(defaultPlan: .blockUntilStopped)
      let task = Task {
        try await transport.challenge(body: Data("wait".utf8))
      }
      while AgentHTTPStubURLProtocol.capturedRequests().isEmpty {
        await Task.yield()
      }
      task.cancel()

      do {
        _ = try await task.value
        Issue.record("expected cancellation")
      } catch {
        #expect(error as? AgentHTTPTransportError == .cancelled)
        #expect(String(describing: error) == "cancelled")
      }
      await AgentHTTPStubURLProtocol.waitForStop()
      #expect(AgentHTTPStubURLProtocol.stopCount() == 1)
    }
  }

  @Test("pre-cancellation returns the same fixed cancellation error without a request")
  func preCancellation() async throws {
    AgentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [])
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()

    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await transport.challenge(body: Data())
    }
    do {
      _ = try await task.value
      Issue.record("expected cancellation")
    } catch {
      #expect(error as? AgentHTTPTransportError == .cancelled)
      #expect(String(describing: error) == "cancelled")
    }
    #expect(AgentHTTPStubURLProtocol.capturedRequests().isEmpty)
  }

  @Test("concurrent inventory requests retain distinct body and bearer state")
  func concurrentRequestsAreIsolated() async throws {
    let firstBody = Data("first-report".utf8)
    let secondBody = Data("second-report".utf8)
    AgentHTTPStubURLProtocol.reset(
      plansByRequestBody: [
        firstBody: .http(statusCode: 201, bodyChunks: [Data("first-response".utf8)]),
        secondBody: .http(statusCode: 200, bodyChunks: [Data("second-response".utf8)]),
      ]
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let firstCredential = try DeviceSessionCredential(bytes: Data(repeating: 1, count: 32))
    let secondCredential = try DeviceSessionCredential(bytes: Data(repeating: 2, count: 32))

    async let first = transport.inventory(body: firstBody, credential: firstCredential)
    async let second = transport.inventory(body: secondBody, credential: secondCredential)
    let responses = try await [first, second]

    #expect(
      responses.map(\.body) == [
        Data("first-response".utf8),
        Data("second-response".utf8),
      ])
    let captured = AgentHTTPStubURLProtocol.capturedRequests()
    let byBody = Dictionary(uniqueKeysWithValues: captured.map { ($0.body, $0.authorization) })
    #expect(byBody[firstBody] == "Bearer AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE")
    #expect(byBody[secondBody] == "Bearer AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI")
  }

  @Test("transport failures never reflect an underlying secret")
  func errorsAreFixedAndSecretFree() async throws {
    let secret = "server-or-credential-material-must-not-escape"
    AgentHTTPStubURLProtocol.reset(defaultPlan: .failure(secret: secret))
    defer { AgentHTTPStubURLProtocol.reset() }

    do {
      _ = try await makeTransport().challenge(body: Data())
      Issue.record("expected transport failure")
    } catch {
      #expect(error as? AgentHTTPTransportError == .transportFailed)
      #expect(!String(describing: error).contains(secret))
      #expect(!String(reflecting: error).contains(secret))
    }
  }

  private func makeTransport() throws -> URLSessionAgentHTTPTransport {
    try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://brewmdm.uk")),
      protocolClasses: [AgentHTTPStubURLProtocol.self]
    )
  }

  private func makeWebSocketTransport(
    factory: AgentWebSocketStubFactory,
    baseOrigin: String = "https://brewmdm.uk"
  ) throws -> URLSessionAgentHTTPTransport {
    try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: baseOrigin)),
      protocolClasses: [AgentHTTPStubURLProtocol.self],
      webSocketConnectionFactory: factory.makeConnection
    )
  }

  private func mirrorOfferResponseBytes() throws -> Data {
    // Independent JSON fixture; the client must POST these bytes unchanged, not re-encode them.
    try JSONSerialization.data(withJSONObject: [
      "schemaId": "urn:brewmdm:protocol:homebrew-mirror-artefact-admission:v1",
      "protocolVersion": 1,
      "operationId": "10000000-0000-4000-8000-000000000001",
      "deliveryAttemptId": "20000000-0000-4000-8000-000000000001",
      "offerDigest": Self.digest,
      "materialisationJobId": "30000000-0000-4000-8000-000000000001",
      "materialisationJobDigest": Self.digest,
      "assignmentId": "40000000-0000-4000-8000-000000000001",
      "assignmentRevision": 1,
      "assignmentDigest": Self.digest,
      "materialisationPlanId": "50000000-0000-4000-8000-000000000001",
      "materialisationPlanDigest": Self.digest,
      "formulaName": "homebrew/core/example",
      "bottleTag": "arm64_tahoe",
      "artefactSha256": String(repeating: "a", count: 64),
      "mirrorUrl": "https://mirror.example.invalid/bottles/example",
    ], options: [.prettyPrinted, .sortedKeys])
  }

  private func acknowledgementBytes() throws -> Data {
    return try JSONEncoder().encode(
      OperationAcknowledgementRequestV1(
        operationId: "10000000-0000-4000-8000-000000000001",
        deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
        offerDigest: Self.digest,
        journalDigest: Self.digest,
        acknowledgedAt: 1
      )
    )
  }

  private func startBytes() throws -> Data {
    try JSONEncoder().encode(
      OperationStartRequestV1(
        operationId: "10000000-0000-4000-8000-000000000001",
        deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
        offerDigest: Self.digest,
        journalDigest: Self.digest,
        policyIdentity: PolicyIdentityV1(effectiveRevision: 1, authenticatedEnvelopeDigest: Self.digest),
        preStateDigest: Self.digest,
        requestedAt: 1
      )
    )
  }

  private func outputChunkBytes() throws -> Data {
    let payload = try buildOperationOutputSummaryBytesV1(
      OperationOutputSummaryV1(
        stdoutCategories: [], stderrCategories: [], termination: "succeeded"
      )
    )
    return try JSONEncoder().encode(
      OperationOutputChunkV1(
        operationId: "10000000-0000-4000-8000-000000000001",
        deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
        offerDigest: Self.digest,
        ordinal: 0,
        payloadDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
          Data(SHA256.hash(data: payload))
        ),
        payload: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(payload)
      )
    )
  }

  private func resultBytes() throws -> Data {
    try JSONEncoder().encode(
      OperationResultV1(
        operationId: "10000000-0000-4000-8000-000000000001",
        deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
        offerDigest: Self.digest,
        journalDigest: Self.digest,
        postStateDigest: nil,
        containmentReportDigest: Self.digest,
        outputManifest: OperationOutputManifestV1(
          disposition: "not-captured",
          chunkDigests: [],
          aggregateDigest: "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU",
          redactedBytes: 0,
          truncated: false
        ),
        completedAt: 1
      )
    )
  }

  private func failureBytes() throws -> Data {
    Data(
      #"{"schemaId":"urn:brewmdm:protocol:operation-failure-request:v1","protocolVersion":1,"operationId":"10000000-0000-4000-8000-000000000001","deliveryAttemptId":"20000000-0000-4000-8000-000000000001","offerDigest":"\#(Self.digest)","journalDigest":"\#(Self.digest)","stage":"prelaunch","failureReason":"policy-changed","failedAt":1}"#.utf8
    )
  }

  private static let digest = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
}

private actor UserOriginTestSessions: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential {
    try DeviceSessionCredential(bytes: Data(0..<32))
  }
}

private actor UserOriginTestTransport: AgentHTTPTransport {
  private var statusCodes: [Int]
  private var telemetryCodes: [Int]

  init(statusCodes: [Int], telemetryCodes: [Int]) {
    self.statusCodes = statusCodes
    self.telemetryCodes = telemetryCodes
  }

  func challenge(body _: Data) throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
  func session(body _: Data, idempotencyKey _: String) throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
  func inventory(body _: Data, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }

  func userOriginCommandAnalytics(
    body _: Data,
    credential _: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    response(statusCode: telemetryCodes.removeFirst())
  }

  func userOriginCommandAnalyticsStatus(
    body _: Data,
    credential _: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    response(statusCode: statusCodes.removeFirst())
  }

  private func response(statusCode: Int) -> AgentHTTPResponse {
    AgentHTTPResponse(statusCode: statusCode, retryAfter: nil, body: Data())
  }
}

private struct InFlightRecordingUserOriginTestTransport: AgentHTTPTransport {
  let recorder: BrewCommandTelemetryRecorder
  let observation: BrewCommandObservationV1

  func challenge(body _: Data) throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
  func session(body _: Data, idempotencyKey _: String) throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
  func inventory(body _: Data, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }

  func userOriginCommandAnalytics(
    body _: Data,
    credential _: DeviceSessionCredential
  ) async -> AgentHTTPResponse {
    recorder.record(observation: observation)
    await Task.yield()
    return response(statusCode: 204)
  }

  func userOriginCommandAnalyticsStatus(
    body _: Data,
    credential _: DeviceSessionCredential
  ) -> AgentHTTPResponse {
    response(statusCode: 204)
  }

  private func response(statusCode: Int) -> AgentHTTPResponse {
    AgentHTTPResponse(statusCode: statusCode, retryAfter: nil, body: Data())
  }
}

private final class UserOriginTestClock: Sendable {
  private let seconds = Mutex<TimeInterval>(1_785_744_000)

  func now() -> Date {
    seconds.withLock { seconds in
      defer { seconds += 300 }
      return Date(timeIntervalSince1970: seconds)
    }
  }
}

extension String {
  fileprivate func repeating(_ count: Int) -> String {
    String(repeating: self, count: count)
  }
}

struct CapturedAgentHTTPRequest: Sendable {
  let url: URL?
  let cachePolicy: URLRequest.CachePolicy
  let method: String?
  let path: String
  let query: String?
  let contentType: String?
  let contentEncoding: String?
  let acceptEncoding: String?
  let idempotencyKey: String?
  let authorization: String?
  let timeout: TimeInterval
  let body: Data

  init(_ request: URLRequest) {
    url = request.url
    cachePolicy = request.cachePolicy
    method = request.httpMethod
    path = request.url?.path ?? ""
    query = request.url?.query
    contentType = request.value(forHTTPHeaderField: "Content-Type")
    contentEncoding = request.value(forHTTPHeaderField: "Content-Encoding")
    acceptEncoding = request.value(forHTTPHeaderField: "Accept-Encoding")
    idempotencyKey = request.value(forHTTPHeaderField: "Idempotency-Key")
    authorization = request.value(forHTTPHeaderField: "Authorization")
    timeout = request.timeoutInterval
    body = Self.readBody(request)
  }

  private static func readBody(_ request: URLRequest) -> Data {
    if let body = request.httpBody {
      return body
    }
    guard let stream = request.httpBodyStream else {
      return Data()
    }
    stream.open()
    defer { stream.close() }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 32 * 1_024)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 {
        return result
      }
      result.append(contentsOf: buffer.prefix(count))
    }
  }
}

private struct CapturedAgentWebSocketCreation: Sendable {
  let method: String?
  let scheme: String?
  let host: String?
  let port: Int?
  let path: String
  let query: String?
  let authorization: String?
  let contentType: String?
  let contentEncoding: String?
  let cookie: String?
  let webSocketExtensions: String?
  let body: Data?
  let maximumMessageSize: Int
  let requestCachePolicy: NSURLRequest.CachePolicy
  let hasURLCache: Bool
  let hasCookieStorage: Bool
  let shouldSetCookies: Bool
  let cookieAcceptPolicy: HTTPCookie.AcceptPolicy
  let hasCredentialStorage: Bool
  let protocolClassCount: Int

  init(
    request: URLRequest,
    configuration: URLSessionConfiguration,
    maximumMessageSize: Int
  ) {
    method = request.httpMethod
    scheme = request.url?.scheme
    host = request.url?.host
    port = request.url?.port
    path = request.url?.path ?? ""
    query = request.url?.query
    authorization = request.value(forHTTPHeaderField: "Authorization")
    contentType = request.value(forHTTPHeaderField: "Content-Type")
    contentEncoding = request.value(forHTTPHeaderField: "Content-Encoding")
    cookie = request.value(forHTTPHeaderField: "Cookie")
    webSocketExtensions = request.value(forHTTPHeaderField: "Sec-WebSocket-Extensions")
    body = request.httpBody
    self.maximumMessageSize = maximumMessageSize
    requestCachePolicy = configuration.requestCachePolicy
    hasURLCache = configuration.urlCache != nil
    hasCookieStorage = configuration.httpCookieStorage != nil
    shouldSetCookies = configuration.httpShouldSetCookies
    cookieAcceptPolicy = configuration.httpCookieAcceptPolicy
    hasCredentialStorage = configuration.urlCredentialStorage != nil
    protocolClassCount = configuration.protocolClasses?.count ?? 0
  }
}

private final class AgentWebSocketStubFactory: @unchecked Sendable {
  private let connection: AgentWebSocketStubConnection
  private let capturedCreation = Mutex<CapturedAgentWebSocketCreation?>(nil)

  init(connection: AgentWebSocketStubConnection) {
    self.connection = connection
  }

  func makeConnection(
    request: URLRequest,
    configuration: URLSessionConfiguration,
    maximumMessageSize: Int
  ) -> any AgentWebSocketConnection {
    capturedCreation.withLock {
      $0 = CapturedAgentWebSocketCreation(
        request: request,
        configuration: configuration,
        maximumMessageSize: maximumMessageSize
      )
    }
    return connection
  }

  func creation() -> CapturedAgentWebSocketCreation? {
    capturedCreation.withLock { $0 }
  }
}

private struct AgentWebSocketStubFailure: Error, Sendable, CustomStringConvertible {
  let secret: String
  var description: String { secret }
}

private final class AgentAuthenticationChallengeSender: NSObject,
  URLAuthenticationChallengeSender
{
  func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
  func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
  func cancel(_ challenge: URLAuthenticationChallenge) {}
  func performDefaultHandling(for challenge: URLAuthenticationChallenge) {}
  func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) {}
}

private enum AgentWebSocketStubPlan: Sendable {
  case message(URLSessionWebSocketTask.Message)
  case invalidResponse
  case unauthorized
  case failure(AgentWebSocketStubFailure)
  case blockUntilClosed
}

private struct AgentWebSocketStubState: Sendable {
  var receiveContinuation: CheckedContinuation<URLSessionWebSocketTask.Message, any Error>?
  var receiveWaiters: [CheckedContinuation<Void, Never>] = []
  var receiveStarted = false
  var closeCount = 0
  var closeCode: URLSessionWebSocketTask.CloseCode?
  var cancelPendingTasks = false
}

private struct AgentWebSocketCloseSnapshot: Sendable {
  let count: Int
  let code: URLSessionWebSocketTask.CloseCode?
  let cancelPendingTasks: Bool
}

private struct NamedCategoriesWebSocket: AgentWebSocketConnection {
  var outputCategories: String? { "failure-missing-bottle" }
  func receive() async throws -> URLSessionWebSocketTask.Message { .string("offer") }
  func close(with _: URLSessionWebSocketTask.CloseCode, cancelPendingTasks _: Bool) {}
}

private final class AgentWebSocketStubConnection: AgentWebSocketConnection,
  @unchecked Sendable
{
  private let plan: AgentWebSocketStubPlan
  private let state = Mutex(AgentWebSocketStubState())

  init(plan: AgentWebSocketStubPlan) {
    self.plan = plan
  }

  func receive() async throws -> URLSessionWebSocketTask.Message {
    let waiters = state.withLock { state in
      state.receiveStarted = true
      defer { state.receiveWaiters.removeAll() }
      return state.receiveWaiters
    }
    for waiter in waiters {
      waiter.resume()
    }

    switch plan {
    case .message(let message):
      return message
    case .invalidResponse:
      throw AgentWebSocketConnectionError.invalidResponse
    case .unauthorized:
      throw AgentWebSocketConnectionError.unauthorized
    case .failure(let error):
      throw error
    case .blockUntilClosed:
      return try await withCheckedThrowingContinuation { continuation in
        state.withLock { $0.receiveContinuation = continuation }
      }
    }
  }

  func close(
    with code: URLSessionWebSocketTask.CloseCode,
    cancelPendingTasks: Bool
  ) {
    let continuation: CheckedContinuation<URLSessionWebSocketTask.Message, any Error>? =
      state.withLock { state in
        guard state.closeCount == 0 else {
          return nil
        }
        state.closeCount += 1
        state.closeCode = code
        state.cancelPendingTasks = cancelPendingTasks
        defer { state.receiveContinuation = nil }
        return state.receiveContinuation
      }
    continuation?.resume(throwing: CancellationError())
  }

  func waitForReceive() async {
    await withCheckedContinuation { continuation in
      let alreadyStarted = state.withLock { state in
        if state.receiveStarted {
          return true
        }
        state.receiveWaiters.append(continuation)
        return false
      }
      if alreadyStarted {
        continuation.resume()
      }
    }
  }

  func closeSnapshot() -> AgentWebSocketCloseSnapshot {
    state.withLock {
      AgentWebSocketCloseSnapshot(
        count: $0.closeCount,
        code: $0.closeCode,
        cancelPendingTasks: $0.cancelPendingTasks
      )
    }
  }
}

private func macOSFactsProtocolVector() throws -> MacOSDeviceFactsV3 {
  let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
  let protocolRoot = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
    .map { URL(fileURLWithPath: $0) }
    ?? repository.appendingPathComponent(".build/checkouts/brewmdm-protocol")
  let bytes = try Data(contentsOf: protocolRoot.appendingPathComponent("vectors/valid/device-facts-macos-v3.json"))
  guard case .macos(let vector) = try DeviceFactsProtocolV3.decode(bytes) else {
    throw DeviceInventoryProtocolError.invalidRecord
  }
  return vector
}

private func macOSFactsFixtureCollector(uncollected: Bool) throws -> MacOSDeviceFactsCollector {
  let vector = try macOSFactsProtocolVector()
  let encoder = JSONEncoder()
  let decoder = JSONDecoder()
  let privacyGrants = try decoder.decode(
    DaemonPrivacyGrantsPayload.self, from: encoder.encode(vector.security.daemonPrivacyGrants)
  )
  let profiles = try vector.configurationProfiles.map {
    try decoder.decode([ConfigurationProfilesSnapshotRecord].self, from: encoder.encode($0))
  }
  return MacOSDeviceFactsCollector(probe: DeviceFactsHostProbe(
    now: { Date(timeIntervalSince1970: 1_788_696_000) },
    operatingSystem: { ("26.6.2", "25G84") },
    modelIdentifier: { "VirtualMac2,1" },
    marketingName: { "Apple Virtual Machine 1" },
    architecture: { .arm64 },
    chip: { "Apple M4 Pro" },
    physicalMemoryBytes: { 8_589_934_592 },
    storage: { (107_374_182_400, 60_000_000_000) },
    uptimeSeconds: { uncollected ? nil : 3_600 },
    locale: { "en_GB" },
    timeZone: { "Europe/London" },
    serialNumber: { uncollected ? nil : vector.hardware.serialNumber },
    systemIntegrityProtectionEnabled: { true },
    fileVaultEnabled: { uncollected ? nil : false },
    gatekeeperEnabled: { true },
    firewallEnabled: { false },
    secureBoot: { uncollected ? nil : .full },
    xprotectVersion: { "5301" },
    daemonPrivacyGrants: { privacyGrants },
    configurationProfiles: { uncollected ? nil : profiles },
    commandLineTools: {
      uncollected ? .init(state: .undetermined, version: nil, path: nil) :
        .init(state: .installed, version: nil, path: "/Library/Developer/CommandLineTools")
    }
  ))
}

private struct MacOSFactsFixtureSession: DeviceSessionAcquiring {
  let credential: DeviceSessionCredential
  func acquireSession() throws -> DeviceSessionCredential { credential }
}

private struct RefusalFixtureSigningKey: DeviceIdentitySigningKey {
  let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper

  func publicKeyX963() async throws -> Data {
    Issue.record("challenge refusal must not read the signing key")
    throw DeviceSessionAcquisitionError.terminal
  }

  func sign(_: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
    Issue.record("challenge refusal must not sign a proof")
    throw DeviceSessionAcquisitionError.terminal
  }
}

enum AgentHTTPStubPlan: Sendable {
  case http(statusCode: Int, headers: [String: String] = [:], bodyChunks: [Data], responseURL: URL? = nil)
  case failure(secret: String)
  case blockUntilStopped
  case blockUntilReleased
}

private struct AgentHTTPStubState: Sendable {
  var defaultPlan: AgentHTTPStubPlan?
  var plansByRequestBody: [Data: AgentHTTPStubPlan] = [:]
  var capturedRequests: [CapturedAgentHTTPRequest] = []
  var stopCount = 0
  var stopWaiters: [CheckedContinuation<Void, Never>] = []
  var startCount = 0
  var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
  var blockedFinishers: [ObjectIdentifier: @Sendable () -> Void] = [:]
}

final class AgentHTTPStubURLProtocol: URLProtocol, @unchecked Sendable {
  private static let state = Mutex(AgentHTTPStubState())

  static func reset(
    defaultPlan: AgentHTTPStubPlan? = nil,
    plansByRequestBody: [Data: AgentHTTPStubPlan] = [:]
  ) {
    state.withLock {
      $0 = AgentHTTPStubState(
        defaultPlan: defaultPlan,
        plansByRequestBody: plansByRequestBody
      )
    }
  }

  static func capturedRequests() -> [CapturedAgentHTTPRequest] {
    state.withLock { $0.capturedRequests }
  }

  static func stopCount() -> Int {
    state.withLock { $0.stopCount }
  }

  static func waitForStop() async {
    await withCheckedContinuation { continuation in
      let alreadyStopped = state.withLock { state in
        if state.stopCount > 0 {
          return true
        }
        state.stopWaiters.append(continuation)
        return false
      }
      if alreadyStopped {
        continuation.resume()
      }
    }
  }

  static func waitForStart(count: Int = 1) async {
    await withCheckedContinuation { continuation in
      let alreadyStarted = state.withLock { state in
        if state.startCount >= count {
          return true
        }
        state.startWaiters.append((count, continuation))
        return false
      }
      if alreadyStarted {
        continuation.resume()
      }
    }
  }

  static func releaseBlockedRequests() {
    let finishers = state.withLock { state in
      let finishers = Array(state.blockedFinishers.values)
      state.blockedFinishers.removeAll()
      return finishers
    }
    for finish in finishers {
      finish()
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let captured = CapturedAgentHTTPRequest(request)
    let plan = Self.state.withLock { state in
      state.capturedRequests.append(captured)
      return state.plansByRequestBody[captured.body] ?? state.defaultPlan
    }
    // Publish the start only once a blocked request can actually be released.
    defer {
      let ready = Self.state.withLock { state in
        state.startCount += 1
        let count = state.startCount
        let waiters = state.startWaiters.filter { $0.0 <= count }
        state.startWaiters.removeAll { $0.0 <= count }
        return waiters
      }
      for (_, waiter) in ready { waiter.resume() }
    }
    guard let plan else {
      client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
      return
    }

    switch plan {
    case .http(let statusCode, let headers, let bodyChunks, let responseURL):
      guard
        let response = HTTPURLResponse(
          url: responseURL ?? request.url!,
          statusCode: statusCode,
          httpVersion: "HTTP/1.1",
          headerFields: headers
        )
      else {
        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
        return
      }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      for chunk in bodyChunks {
        client?.urlProtocol(self, didLoad: chunk)
      }
      client?.urlProtocolDidFinishLoading(self)
    case .failure(let secret):
      client?.urlProtocol(
        self,
        didFailWithError: NSError(domain: secret, code: 1)
      )
    case .blockUntilStopped:
      break
    case .blockUntilReleased:
      // URLProtocol is not Sendable: keep the instance out of the Sendable state and
      // hand it back only through this closure, used once by releaseBlockedRequests.
      nonisolated(unsafe) let blocked = self
      Self.state.withLock { $0.blockedFinishers[ObjectIdentifier(blocked)] = { blocked.finishSuccessfully() } }
    }
  }

  override func stopLoading() {
    _ = Self.state.withLock { $0.blockedFinishers.removeValue(forKey: ObjectIdentifier(self)) }
    let waiters = Self.state.withLock { state in
      state.stopCount += 1
      defer { state.stopWaiters.removeAll() }
      return state.stopWaiters
    }
    for waiter in waiters {
      waiter.resume()
    }
  }

  private func finishSuccessfully() {
    guard let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
    ) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
  }
}

private enum AgentSessionTaskCompletion: Equatable, Sendable {
  case succeeded
  case failed(domain: String, code: Int)
}

private final class AgentSessionCloseObserver: NSObject, URLSessionTaskDelegate {
  private struct State: Sendable {
    var completions: [Int: AgentSessionTaskCompletion] = [:]
    var completionWaiters: [
      Int: [CheckedContinuation<AgentSessionTaskCompletion, Never>]
    ] = [:]
    var invalidated = false
    var invalidationWaiters: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    let completion: AgentSessionTaskCompletion
    if let error {
      let nsError = error as NSError
      completion = .failed(domain: nsError.domain, code: nsError.code)
    } else {
      completion = .succeeded
    }
    let waiters = state.withLock { state in
      state.completions[task.taskIdentifier] = completion
      defer { state.completionWaiters[task.taskIdentifier] = nil }
      return state.completionWaiters[task.taskIdentifier] ?? []
    }
    for waiter in waiters { waiter.resume(returning: completion) }
  }

  func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
    let waiters = state.withLock { state in
      state.invalidated = true
      defer { state.invalidationWaiters.removeAll() }
      return state.invalidationWaiters
    }
    for waiter in waiters { waiter.resume() }
  }

  func waitForCompletion(of task: URLSessionTask) async -> AgentSessionTaskCompletion {
    await withCheckedContinuation { continuation in
      let completion: AgentSessionTaskCompletion? = state.withLock { state in
        if let completion = state.completions[task.taskIdentifier] {
          return completion
        }
        state.completionWaiters[task.taskIdentifier, default: []].append(continuation)
        return nil
      }
      if let completion { continuation.resume(returning: completion) }
    }
  }

  func waitForInvalidation() async {
    await withCheckedContinuation { continuation in
      let alreadyInvalidated = state.withLock { state in
        if state.invalidated { return true }
        state.invalidationWaiters.append(continuation)
        return false
      }
      if alreadyInvalidated { continuation.resume() }
    }
  }
}

private extension URLSession {
  func tasks() async -> [URLSessionTask] {
    await withCheckedContinuation { continuation in
      getAllTasks { continuation.resume(returning: $0) }
    }
  }
}
