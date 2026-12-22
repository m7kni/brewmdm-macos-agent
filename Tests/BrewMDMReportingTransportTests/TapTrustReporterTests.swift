import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("Tap trust reporter")
struct TapTrustReporterTests {
  @Test("an accepted report is sent once, and a changed one is sent again")
  func settlesOnReceipt() async throws {
    let server = try ReportServer([.committed, .committed])
    await server.reporter().deliver(try Self.report(observedAt: 100))
    await server.reporter().deliver(try Self.report(observedAt: 200))
    #expect(server.bodies.count == 1)
    await server.reporter().deliver(try Self.report(observedAt: 300, state: .unavailable))
    #expect(try server.bodies.map { try TapTrustReportCodecV2.decode($0).observedAt } == [100, 300])
  }

  @Test("a lost answer is retried with the same bytes after the wait", arguments: [429, 500, 502, 503, 504])
  func backsOffAndReplays(_ status: Int) async throws {
    let server = try ReportServer([.status(status, retryAfter: "120"), .replayed])
    await server.reporter().deliver(try Self.report(observedAt: 100))
    server.advance(119)
    await server.reporter().deliver(try Self.report(observedAt: 219))
    #expect(server.bodies.count == 1)
    server.advance(1)
    await server.reporter().deliver(try Self.report(observedAt: 220))
    #expect(server.bodies.count == 2)
    #expect(server.bodies[0] == server.bodies[1])
    server.advance(1_000)
    await server.reporter().deliver(try Self.report(observedAt: 1_220))
    #expect(server.bodies.count == 2)
  }

  @Test("a conflict stops the report for good")
  func stopsOnConflict() async throws {
    let server = try ReportServer([.status(409)])
    await server.reporter().deliver(try Self.report(observedAt: 100))
    server.advance(10_000)
    await server.reporter().deliver(try Self.report(observedAt: 10_100))
    #expect(server.bodies.count == 1)
  }

  @Test("a refused report is tried a few times and then dropped")
  func boundsRefusals() async throws {
    let server = try ReportServer(Array(repeating: .status(400), count: 20))
    for _ in 0..<20 {
      await server.reporter().deliver(try Self.report(observedAt: 100))
      server.advance(900)
    }
    #expect(server.bodies.count == TapTrustReporter.refusalLimit)
  }

  @Test("an expired session is replaced once within the attempt")
  func replacesSession() async throws {
    let server = try ReportServer([.status(401), .committed])
    await server.reporter().deliver(try Self.report(observedAt: 100))
    #expect(server.bodies.count == 2)
    #expect(await server.sessions.invalidations == 1)
  }

  @Test("the report uses the authenticated JSON route")
  func wireContract() async throws {
    let body = try TapTrustReportCodecV2.encode(Self.report(observedAt: 100))
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: #require(URL(string: "https://device.example.invalid")),
      protocolClasses: [ReportStubURLProtocol.self]
    )
    let response = try await transport.tapTrustApplicationReport(
      body: body, credential: DeviceSessionCredential(bytes: Data(0..<32)))
    #expect(response.statusCode == 200)
    let request = try #require(ReportStubURLProtocol.captured.withLock { $0 })
    #expect(request.url?.path == "/agent/v1/tap-trust-application-reports")
    #expect(request.url?.query == nil)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
    #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == nil)
    #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)
  }

  private static func report(
    observedAt: UInt64, state: TapTrustReportStateV2 = .verified
  ) throws -> TapTrustApplicationReportV2 {
    let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 7, count: 32))
    return TapTrustApplicationReportV2(
      instanceId: "10000000-0000-4000-8000-000000000001", deviceId: "20000000-0000-4000-8000-000000000002",
      policyIdentity: PolicyIdentityV1(effectiveRevision: 11, authenticatedEnvelopeDigest: digest),
      observedAt: observedAt, state: state,
      appliedTaps: state == .verified
        ? [TapTrustReportRowV2(repairKey: digest, remote: "https://github.com/acme/homebrew-tools")] : nil)
  }
}

private enum ReportAnswer: Sendable {
  case committed
  case replayed
  case status(Int, retryAfter: String? = nil)

  var response: AgentHTTPResponse {
    switch self {
    case .committed:
      .init(statusCode: 200, retryAfter: nil, body: Data(#"{"status":"committed","receivedAt":1}"#.utf8))
    case .replayed:
      .init(statusCode: 200, retryAfter: nil, body: Data(#"{"status":"replayed","receivedAt":1}"#.utf8))
    case .status(let code, let retryAfter):
      .init(statusCode: code, retryAfter: retryAfter, body: Data("{}".utf8))
    }
  }
}

/// Every reporter is new, so only the file on disk carries state between calls.
private final class ReportServer: TapTrustReportTransport {
  private struct State {
    var answers: [ReportAnswer]
    var bodies: [Data] = []
    var now = Date(timeIntervalSince1970: 1_800_000_000)
  }

  let sessions = ReportSessions()
  private let directory: String
  private let state: Mutex<State>

  init(_ answers: [ReportAnswer]) throws {
    directory = "/private/tmp/brewmdm-tap-report-\(UUID().uuidString)"
    state = Mutex(State(answers: answers))
    try FileManager.default.createDirectory(
      atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  }

  deinit { try? FileManager.default.removeItem(atPath: directory) }

  var bodies: [Data] { state.withLock { $0.bodies } }
  func advance(_ seconds: TimeInterval) { state.withLock { $0.now += seconds } }
  private func now() -> Date { state.withLock { $0.now } }

  func reporter() -> TapTrustReporter {
    TapTrustReporter(
      sessionAcquirer: sessions, transport: self, directory: directory,
      retryPolicy: ReportingRetryPolicy(now: { self.now() }, random: { 0 }), now: { self.now() })
  }

  func tapTrustApplicationReport(body: Data, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse {
    try state.withLock { state in
      state.bodies.append(body)
      guard !state.answers.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
      return state.answers.removeFirst().response
    }
  }
}

private actor ReportSessions: DeviceSessionAcquiring {
  private(set) var invalidations = 0
  func acquireSession() throws -> DeviceSessionCredential { try .init(bytes: Data(0..<32)) }
  func invalidateSession(rejectedCredential _: DeviceSessionCredential) { invalidations += 1 }
}

private final class ReportStubURLProtocol: URLProtocol {
  static let captured = Mutex<URLRequest?>(nil)
  override static func canInit(with _: URLRequest) -> Bool { true }
  override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    Self.captured.withLock { $0 = request }
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])
    else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(#"{"status":"committed","receivedAt":1}"#.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
