import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEnrollmentTransport

@Suite("URLSession enrollment HTTP transport", .serialized)
struct URLSessionEnrollmentHTTPTransportTests {
  @Test("origin validation accepts only a bare HTTPS origin")
  func originValidation() throws {
    _ = try URLSessionEnrollmentHTTPTransport(
      baseOrigin: #require(URL(string: "https://brewmdm.uk")))
    _ = try URLSessionEnrollmentHTTPTransport(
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
      #expect(throws: EnrollmentHTTPTransportError.invalidOrigin) {
        _ = try URLSessionEnrollmentHTTPTransport(
          baseOrigin: #require(URL(string: invalid)))
      }
    }
  }

  @Test("ephemeral configuration disables ambient cache cookie and credential state")
  func ephemeralConfiguration() {
    let configuration = URLSessionEnrollmentHTTPTransport.makeConfiguration(
      protocolClasses: [EnrollmentHTTPStubURLProtocol.self])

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

  @Test("operations send only the fixed enrollment routes and header profiles")
  func fixedOperations() async throws {
    EnrollmentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: [Data("response".utf8)]))
    defer { EnrollmentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let claimID = "98d7604d-60a8-4ccc-a149-7b3d093d79f2"
    let claimSecret = try DeviceClaimSecret(bytes: Data((0...31).map(UInt8.init)))

    _ = try await transport.createClaim(body: Data("initiation".utf8))
    _ = try await transport.provePreapproval(
      body: Data("preapproval".utf8), claimID: claimID, claimSecret: claimSecret)
    _ = try await transport.claimChallenge(
      body: Data("{}".utf8), claimID: claimID, claimSecret: claimSecret)
    _ = try await transport.completeEnrollment(
      body: Data("completion".utf8),
      claimID: claimID,
      claimSecret: claimSecret,
      idempotencyKey: "canonical-idempotency-key")

    let requests = EnrollmentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.count == 4)
    #expect(requests.map(\.method) == ["POST", "POST", "POST", "POST"])
    #expect(requests.map(\.path) == [
      "/agent/v1/enrollment/claims",
      "/agent/v1/enrollment/complete",
      "/agent/v1/enrollment/challenges",
      "/agent/v1/enrollment/complete",
    ])
    #expect(requests.map(\.contentType) == [
      "application/json", "application/json", "application/json", "application/json",
    ])
    #expect(requests.map(\.idempotencyKey) == [nil, nil, nil, "canonical-idempotency-key"])
    #expect(requests.map(\.claimID) == [nil, claimID, claimID, claimID])
    #expect(requests.map(\.authorization) == [
      nil,
      "BrewMDM-Claim AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
      "BrewMDM-Claim AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
      "BrewMDM-Claim AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
    ])
    #expect(requests.map(\.timeout) == [30, 30, 30, 30])
    #expect(requests.map(\.body) == [
      Data("initiation".utf8),
      Data("preapproval".utf8),
      Data("{}".utf8),
      Data("completion".utf8),
    ])
  }

  @Test("one transport retains its isolated URLSession across sequential requests")
  func reusesSessionForSequentialRequests() async throws {
    EnrollmentHTTPStubURLProtocol.reset(
      defaultPlan: .http(statusCode: 200, bodyChunks: []))
    defer { EnrollmentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()

    _ = try await transport.createClaim(body: Data("first".utf8))
    _ = try await transport.createClaim(body: Data("second".utf8))

    let taskIdentifiers = EnrollmentHTTPStubURLProtocol.capturedRequests()
      .compactMap(\.taskIdentifier)
    #expect(taskIdentifiers.count == 2)
    #expect(Set(taskIdentifiers).count == 2)
  }

  @Test("request bounds reject one byte over the generated limit before dispatch")
  func requestBounds() async throws {
    EnrollmentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: []))
    defer { EnrollmentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()

    _ = try await transport.createClaim(
      body: Data(repeating: 0, count: DeviceAuthenticationV2Limits.enrollmentIngressBytes)
    )
    await #expect(throws: EnrollmentHTTPTransportError.requestTooLarge) {
      _ = try await transport.createClaim(
        body: Data(
          repeating: 0,
          count: DeviceAuthenticationV2Limits.enrollmentIngressBytes + 1
        )
      )
    }
    #expect(EnrollmentHTTPStubURLProtocol.capturedRequests().count == 1)
  }

  @Test("claim and idempotency inputs reject malformed header material before dispatch")
  func headerInputValidation() async throws {
    EnrollmentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: []))
    defer { EnrollmentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()
    let claimSecret = try DeviceClaimSecret(bytes: Data(repeating: 7, count: 32))

    await #expect(throws: EnrollmentHTTPTransportError.invalidRequest) {
      _ = try await transport.claimChallenge(
        body: Data(), claimID: "not-a-uuid", claimSecret: claimSecret)
    }
    for invalid in [
      "a".repeating(15),
      "a".repeating(129),
      "123456789012345 ",
      "123456789012345\t",
      "123456789012345é",
    ] {
      await #expect(throws: EnrollmentHTTPTransportError.invalidRequest) {
        _ = try await transport.completeEnrollment(
          body: Data(),
          claimID: "98d7604d-60a8-4ccc-a149-7b3d093d79f2",
          claimSecret: claimSecret,
          idempotencyKey: invalid)
      }
    }
    #expect(EnrollmentHTTPStubURLProtocol.capturedRequests().isEmpty)
  }

  @Test("response capture accepts the generated limit and rejects one byte over it")
  func responseBounds() async throws {
    let bodyAtLimit = Data(
      repeating: 1,
      count: DeviceAuthenticationV2Limits.enrollmentIngressBytes
    )
    EnrollmentHTTPStubURLProtocol.reset(plansByRequestBody: [
      Data("at-limit".utf8): .http(statusCode: 200, bodyChunks: [bodyAtLimit]),
      Data("over-limit".utf8): .http(statusCode: 200, bodyChunks: [bodyAtLimit, Data([2])]),
    ])
    defer { EnrollmentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()

    let response = try await transport.createClaim(body: Data("at-limit".utf8))
    #expect(response.body == bodyAtLimit)
    await #expect(throws: EnrollmentHTTPTransportError.responseTooLarge) {
      _ = try await transport.createClaim(body: Data("over-limit".utf8))
    }
  }

  @Test("response returns only bounded policy inputs")
  func boundedResponse() async throws {
    EnrollmentHTTPStubURLProtocol.reset(defaultPlan: .http(
      statusCode: 503,
      headers: ["Retry-After": "60", "X-Ignored": "server-secret"],
      bodyChunks: [Data("fixed-body".utf8)]))
    defer { EnrollmentHTTPStubURLProtocol.reset() }

    let response = try await makeTransport().createClaim(body: Data())

    #expect(response.statusCode == 503)
    #expect(response.retryAfter == "60")
    #expect(response.body == Data("fixed-body".utf8))
  }

  @Test("redirect delegate declines every replacement request")
  func redirectsAreDenied() async throws {
    let delegate = EnrollmentHTTPRedirectDenyingDelegate()
    let session = URLSession(configuration: .ephemeral)
    let originalURL = try #require(URL(string: "https://brewmdm.uk/original"))
    let redirectURL = try #require(URL(string: "https://attacker.invalid/steal"))
    let task = session.dataTask(with: originalURL)
    let redirectResponse = try #require(HTTPURLResponse(
      url: originalURL,
      statusCode: 302,
      httpVersion: "HTTP/1.1",
      headerFields: ["Location": "https://attacker.invalid/steal"]))

    let followed = await withCheckedContinuation { continuation in
      delegate.urlSession(session, task: task, willPerformHTTPRedirection: redirectResponse,
                          newRequest: URLRequest(url: redirectURL)) {
        continuation.resume(returning: $0)
      }
    }
    #expect(followed == nil)
    session.invalidateAndCancel()
  }

  @Test("pre-cancellation sends nothing and returns a fixed pre-dispatch error")
  func preCancellation() async throws {
    EnrollmentHTTPStubURLProtocol.reset(defaultPlan: .http(statusCode: 200, bodyChunks: []))
    defer { EnrollmentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()

    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await transport.createClaim(body: Data())
    }
    await #expect(throws: EnrollmentHTTPTransportError.cancelledPreDispatch) {
      _ = try await task.value
    }
    #expect(EnrollmentHTTPStubURLProtocol.capturedRequests().isEmpty)
  }

  @Test("in-flight cancellation returns a fixed post-dispatch error")
  func cancellation() async throws {
    EnrollmentHTTPStubURLProtocol.reset(defaultPlan: .blockUntilStopped)
    defer { EnrollmentHTTPStubURLProtocol.reset() }
    let transport = try makeTransport()

    let task = Task { try await transport.createClaim(body: Data("wait".utf8)) }
    while EnrollmentHTTPStubURLProtocol.capturedRequests().isEmpty {
      await Task.yield()
    }
    task.cancel()

    await #expect(throws: EnrollmentHTTPTransportError.cancelledPostDispatch) {
      _ = try await task.value
    }
    #expect(EnrollmentHTTPStubURLProtocol.waitForStop())
    #expect(EnrollmentHTTPStubURLProtocol.stopCount() == 1)
  }

  @Test("post-dispatch failures stay fixed and never reflect claim secret material")
  func redactedTransportFailure() async throws {
    let secret = "server-or-claim-material-must-not-escape"
    EnrollmentHTTPStubURLProtocol.reset(defaultPlan: .failure(secret: secret))
    defer { EnrollmentHTTPStubURLProtocol.reset() }

    do {
      _ = try await makeTransport().createClaim(body: Data())
      Issue.record("expected transport failure")
    } catch {
      #expect(error as? EnrollmentHTTPTransportError == .transportFailedPostDispatch)
      #expect(!String(describing: error).contains(secret))
      #expect(!String(reflecting: error).contains(secret))
    }
  }

  private func makeTransport() throws -> URLSessionEnrollmentHTTPTransport {
    try URLSessionEnrollmentHTTPTransport(
      baseOrigin: #require(URL(string: "https://brewmdm.uk")),
      protocolClasses: [EnrollmentHTTPStubURLProtocol.self])
  }
}

extension String {
  fileprivate func repeating(_ count: Int) -> String { String(repeating: self, count: count) }
}

private struct CapturedEnrollmentHTTPRequest: Sendable {
  let taskIdentifier: Int?
  let method: String?
  let path: String
  let contentType: String?
  let idempotencyKey: String?
  let claimID: String?
  let authorization: String?
  let timeout: TimeInterval
  let body: Data

  init(_ request: URLRequest, taskIdentifier: Int?) {
    self.taskIdentifier = taskIdentifier
    method = request.httpMethod
    path = request.url?.path ?? ""
    contentType = request.value(forHTTPHeaderField: "Content-Type")
    idempotencyKey = request.value(forHTTPHeaderField: "Idempotency-Key")
    claimID = request.value(forHTTPHeaderField: "BrewMDM-Claim-Id")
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

private enum EnrollmentHTTPStubPlan: Sendable {
  case http(statusCode: Int, headers: [String: String] = [:], bodyChunks: [Data])
  case failure(secret: String)
  case blockUntilStopped
}

private struct EnrollmentHTTPStubState: Sendable {
  var defaultPlan: EnrollmentHTTPStubPlan?
  var plansByRequestBody: [Data: EnrollmentHTTPStubPlan] = [:]
  var capturedRequests: [CapturedEnrollmentHTTPRequest] = []
  var stopCount = 0
}

private final class EnrollmentHTTPStubURLProtocol: URLProtocol {
  private static let state = Mutex(EnrollmentHTTPStubState())
  private static let stopped = DispatchSemaphore(value: 0)

  static func reset(
    defaultPlan: EnrollmentHTTPStubPlan? = nil,
    plansByRequestBody: [Data: EnrollmentHTTPStubPlan] = [:]
  ) {
    state.withLock {
      $0 = EnrollmentHTTPStubState(
        defaultPlan: defaultPlan,
        plansByRequestBody: plansByRequestBody)
    }
    while stopped.wait(timeout: .now()) == .success {}
  }

  static func capturedRequests() -> [CapturedEnrollmentHTTPRequest] {
    state.withLock { $0.capturedRequests }
  }

  static func stopCount() -> Int { state.withLock { $0.stopCount } }

  static func waitForStop() -> Bool {
    stopped.wait(timeout: .now() + 5) == .success
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let captured = CapturedEnrollmentHTTPRequest(
      request,
      taskIdentifier: task?.taskIdentifier
    )
    let plan = Self.state.withLock { state -> EnrollmentHTTPStubPlan? in
      state.capturedRequests.append(captured)
      return state.plansByRequestBody[captured.body] ?? state.defaultPlan
    }
    guard let plan else {
      client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
      return
    }
    switch plan {
    case .http(let statusCode, let headers, let bodyChunks):
      guard let response = HTTPURLResponse(
        url: request.url!, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)
      else {
        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
        return
      }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      for chunk in bodyChunks { client?.urlProtocol(self, didLoad: chunk) }
      client?.urlProtocolDidFinishLoading(self)
    case .failure(let secret):
      client?.urlProtocol(self, didFailWithError: NSError(domain: secret, code: 1))
    case .blockUntilStopped:
      break
    }
  }

  override func stopLoading() {
    Self.state.withLock { $0.stopCount += 1 }
    Self.stopped.signal()
  }
}
