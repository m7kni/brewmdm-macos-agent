import BrewMDMDeviceIdentity
import BrewMDMProtocol
import BrewMDMXPC
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMReportingTransport

struct BrewMDMPendingNativeUpdatesTests {
  @Test("the scoped status reply transfers only checked mounted pending-native bytes")
  func pendingNativeStatusRead() async throws {
    let provision = try Self.mountedPacket("pending-v1.json", status: 200)
    let refusal = try Self.mountedPacket("unavailable.json", status: 503)
    let original = try #require(String(data: provision, encoding: .utf8))
    let duplicate = original.replacingOccurrences(
      of: #""state":"known""#, with: #""state":"known","state":"known""#)
    let wrong = original.replacingOccurrences(
      of: "brewmdm.pending-native-updates/v1", with: "brewmdm.other/v1")
    let extra = original.replacingOccurrences(
      of: #""result":"observed""#, with: #""result":"observed","action":"install""#)
    let origin = try #require(URL(string: "https://pending-native.example.invalid"))
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: origin, protocolClasses: [PendingNativeURLFixture.self])
    let fixtureBytes = Data((0..<DeviceAuthenticationV2Limits.credentialBytes).map(UInt8.init))
    let credential = try DeviceSessionCredential(bytes: fixtureBytes)
    let cases: [PendingNativeReadCase] =
      [
        .init(
          status: 200, body: provision, allowed: true, changesSession: false, expected: provision),
        .init(status: 200, body: provision, allowed: false, changesSession: false, expected: nil),
        .init(status: 200, body: provision, allowed: true, changesSession: true, expected: nil),
        .init(status: 503, body: refusal, allowed: true, changesSession: false, expected: nil),
        .init(status: 503, body: provision, allowed: true, changesSession: false, expected: nil),
      ]
      + [duplicate, wrong, extra, "{"].map {
        PendingNativeReadCase(
          status: 200, body: Data($0.utf8), allowed: true, changesSession: false, expected: nil)
      }

    for sample in cases {
      PendingNativeURLFixture.prepare(status: sample.status, body: sample.body)
      let authority = PendingNativeAuthorityFixture(changesSession: sample.changesSession)
      let service = BrewMDMDaemonCompanionNotices(
        requestContext: { throw AgentHTTPTransportError.invalidRequest },
        pendingNativeContext: {
          .init(
            transport: transport, credential: credential,
            requireCurrent: { try await authority.check() })
        }
      )
      let catalogue = BrewMDMDaemonSelfInstallSubmitter {
        throw AgentHTTPTransportError.invalidRequest
      }
      let status = BrewMDMDaemonStatusService(
        provider: PendingNativeStatusFixture(),
        selfInstallSubmitter: catalogue, catalogueSubmitter: catalogue, noticesService: service,
        peer: .init(
          effectiveUserIdentifier: 501, effectiveGroupIdentifier: 20, processIdentifier: 123,
          auditSessionIdentifier: 23),
        permitsSelfInstall: sample.allowed
      )
      let bytes: Data? = await withCheckedContinuation { continuation in
        status.pendingNativeUpdates { continuation.resume(returning: $0) }
      }
      #expect(
        bytes == sample.expected,
        "The authorised positive must preserve the mounted packet byte for byte")
      let requests = PendingNativeURLFixture.requests
      try #require(requests.count == (sample.allowed ? 1 : 0))
      if let request = requests.first {
        #expect(
          request.url?.absoluteString
            == "https://pending-native.example.invalid/agent/v1/notices/pending-native-updates")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil && request.httpBodyStream == nil)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == nil)
        #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == nil)
        let bearer = request.value(forHTTPHeaderField: "Authorization")
        let expected = fixtureBytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
        #expect(bearer == "Bearer \(expected)")
      }
    }
  }

  private static func mountedPacket(_ name: String, status: Int) throws -> Data {
    let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Fixtures/PendingNativeUpdates")
    let manifest = try JSONDecoder().decode(
      MountedPendingNativeManifest.self,
      from: Data(contentsOf: fixtures.appendingPathComponent("manifest.json")))
    let entry = try #require(manifest.packets[name])
    let data = try Data(contentsOf: fixtures.appendingPathComponent(name))
    try #require(manifest.synthetic && entry.httpStatus == status && data.count == entry.bytes)
    try #require(
      SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == entry.sha256)
    return data
  }
}

private struct PendingNativeReadCase {
  let status: Int
  let body: Data
  let allowed: Bool
  let changesSession: Bool
  let expected: Data?
}

private struct MountedPendingNativeManifest: Decodable {
  let synthetic: Bool
  let packets: [String: MountedPendingNativePacket]
}

private struct MountedPendingNativePacket: Decodable {
  let httpStatus: Int
  let sha256: String
  let bytes: Int

  enum CodingKeys: String, CodingKey {
    case httpStatus = "http_status"
    case sha256, bytes
  }
}

private struct PendingNativeStatusFixture: BrewMDMDaemonStatusProviding {
  func daemonStatus() -> BrewMDMDaemonStatusSnapshot { .init(state: .enrolled) }
}

private actor PendingNativeAuthorityFixture {
  let changesSession: Bool
  private var checked = false

  init(changesSession: Bool) { self.changesSession = changesSession }

  func check() throws {
    if checked && changesSession {
      throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
    }
    checked = true
  }
}

private final class PendingNativeURLFixture: URLProtocol {
  private struct State: Sendable {
    let status: Int
    let body: Data
    var requests: [URLRequest] = []
  }

  private static let state = Mutex(State(status: 500, body: Data()))

  static func prepare(status: Int, body: Data) {
    state.withLock { $0 = State(status: status, body: body) }
  }

  static var requests: [URLRequest] { state.withLock { $0.requests } }

  override static func canInit(with request: URLRequest) -> Bool { true }
  override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let plan = Self.state.withLock { state in
      state.requests.append(request)
      return (state.status, state.body)
    }
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: plan.0, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: plan.1)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
