import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("URLSession agent HTTP transport", .serialized)
struct URLSessionAgentHTTPTransportTests {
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
    #expect(configuration.timeoutIntervalForRequest == 30)
    #expect(configuration.timeoutIntervalForResource == 60)
    #expect(configuration.protocolClasses?.count == 1)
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
  }

  @Test("remote operation poll cancellation invalidates the URLSession with a fixed error")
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
    session.invalidateAndCancel()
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

extension String {
  fileprivate func repeating(_ count: Int) -> String {
    String(repeating: self, count: count)
  }
}

private struct CapturedAgentHTTPRequest: Sendable {
  let method: String?
  let path: String
  let contentType: String?
  let contentEncoding: String?
  let idempotencyKey: String?
  let authorization: String?
  let timeout: TimeInterval
  let body: Data

  init(_ request: URLRequest) {
    method = request.httpMethod
    path = request.url?.path ?? ""
    contentType = request.value(forHTTPHeaderField: "Content-Type")
    contentEncoding = request.value(forHTTPHeaderField: "Content-Encoding")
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

private enum AgentHTTPStubPlan: Sendable {
  case http(statusCode: Int, headers: [String: String] = [:], bodyChunks: [Data])
  case failure(secret: String)
  case blockUntilStopped
}

private struct AgentHTTPStubState: Sendable {
  var defaultPlan: AgentHTTPStubPlan?
  var plansByRequestBody: [Data: AgentHTTPStubPlan] = [:]
  var capturedRequests: [CapturedAgentHTTPRequest] = []
  var stopCount = 0
  var stopWaiters: [CheckedContinuation<Void, Never>] = []
}

private final class AgentHTTPStubURLProtocol: URLProtocol {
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

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let captured = CapturedAgentHTTPRequest(request)
    let plan = Self.state.withLock { state -> AgentHTTPStubPlan? in
      state.capturedRequests.append(captured)
      return state.plansByRequestBody[captured.body] ?? state.defaultPlan
    }
    guard let plan else {
      client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
      return
    }

    switch plan {
    case .http(let statusCode, let headers, let bodyChunks):
      guard
        let response = HTTPURLResponse(
          url: request.url!,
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
    }
  }

  override func stopLoading() {
    let waiters = Self.state.withLock { state in
      state.stopCount += 1
      defer { state.stopWaiters.removeAll() }
      return state.stopWaiters
    }
    for waiter in waiters {
      waiter.resume()
    }
  }
}
