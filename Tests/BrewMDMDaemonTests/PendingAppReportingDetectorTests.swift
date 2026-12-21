import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMMacOSProcess
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

struct PendingAppReportingDetectorTests {
  @Test("daemon pending-app reporting uses the upgrade-safety detector")
  func daemonSelectsUpgradeSafetyDetector() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(
      contentsOf: root.appendingPathComponent("Sources/BrewMDMDaemon/main.swift"),
      encoding: .utf8)
    #expect(
      source.contains("pendingAppObserver: DarwinUpgradeSafetyBlockingProcessDetector."),
      "Pending-app reporting must reuse DarwinUpgradeSafetyBlockingProcessDetector")
  }

  @Test("scoped reports keep a proven match and never turn incomplete evidence into closed")
  func scopedReceiptsPreserveObservationCertainty() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let contents = directory.appendingPathComponent("Fixture Tool.app/Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let plist = try PropertyListSerialization.data(
      fromPropertyList: ["CFBundleIdentifier": PendingAppReportHTTPFixture.bundle], format: .xml,
      options: 0)
    try plist.write(to: contents.appendingPathComponent("Info.plist"))

    let matchedPath = contents.appendingPathComponent("MacOS/Fixture Tool").path
    let missingPlist = directory.appendingPathComponent("Missing.app/Contents/MacOS/Tool").path
    let unresolvedPath = "42 (unavailable)"
    let ordinaryPath = "/sbin/launchd"
    let sampledAt: UInt64 = 1_797_140_120
    let running = PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
    let closed = PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .notRunning)
    let unknown = PendingAppEvidenceV1(result: .unknown)
    struct ObservationCase {
      let label: String
      let sample: AppObservationProcessResult?
      let expected: PendingAppEvidenceV1
    }
    let cases: [ObservationCase] = [
      .init(label: "matched", sample: Self.processSample(matchedPath), expected: running),
      .init(label: "complete without match", sample: Self.processSample(ordinaryPath), expected: closed),
      .init(label: "unresolved path and missing metadata with match",
            sample: Self.processSample(unresolvedPath, missingPlist, matchedPath), expected: running),
      .init(label: "unresolved path without match", sample: Self.processSample(unresolvedPath, ordinaryPath), expected: unknown),
      .init(label: "missing bundle metadata", sample: Self.processSample(missingPlist), expected: unknown),
      .init(label: "failed snapshot", sample: nil, expected: unknown),
      .init(label: "unusable timed-out snapshot",
            sample: .init(exitStatus: 0, stdout: Data(matchedPath.utf8), timedOut: true), expected: unknown),
    ]

    let origin = try #require(URL(string: "https://pending-app.example.invalid"))
    let transport = try URLSessionAgentHTTPTransport(
      baseOrigin: origin, protocolClasses: [PendingAppReportHTTPFixture.self])
    let generation = AppReportingEnrolmentGeneration(
      origin: origin.absoluteString, instanceID: "fixture-instance", deviceID: "fixture-device",
      keyID: "fixture-key", deviceAuthorityVersion: 1, expectedPolicyKeyEpoch: nil)
    let session = PendingAppReportSession(credential: try DeviceSessionCredential(
      bytes: Data(repeating: 1, count: DeviceAuthenticationV2Limits.credentialBytes)))
    defer { PendingAppReportHTTPFixture.reset() }
    for scenario in cases {
      PendingAppReportHTTPFixture.reset()
      let reporter = AppObservationReportClient(
        currentGeneration: { generation }, sessionAcquirer: session, transport: transport,
        pendingAppObserver: DarwinUpgradeSafetyBlockingProcessDetector.pendingAppObserver(
          processRunner: PendingAppReportProcessFixture(sample: scenario.sample)),
        now: { sampledAt })
      let pass = try await reporter.reportOnce()
      #expect(pass == AppObservationReportPassSummary(disposition: .completed, scopesFetched: 1, receiptsSubmitted: 1), "\(scenario.label)")
      let posts = PendingAppReportHTTPFixture.posts
      try #require(posts.count == 1, "\(scenario.label)")
      let receipt = try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(posts[0])
      #expect(receipt.scopeId == PendingAppReportHTTPFixture.scope)
      #expect(receipt.bundleIdentifier == PendingAppReportHTTPFixture.bundle)
      #expect(receipt.sampledAt == sampledAt)
      #expect(receipt.evidence == scenario.expected, "\(scenario.label)")
    }
  }

  private static func processSample(_ rows: String...) -> AppObservationProcessResult {
    AppObservationProcessResult(exitStatus: 0, stdout: Data(rows.joined(separator: "\n").utf8))
  }
}

private struct PendingAppReportProcessFixture: AppObservationProcessRunning {
  let sample: AppObservationProcessResult?

  func executablePath(forPID _: Int32) -> String? { nil }

  func run(
    executablePath: String, arguments: [String], maximumBytes _: Int, timeout _: TimeInterval
  ) -> AppObservationProcessResult? {
    guard executablePath == "/bin/ps", arguments == ["-axo", "pid=,comm="] else { return nil }
    return sample
  }
}

private struct PendingAppReportSession: DeviceSessionAcquiring {
  let credential: DeviceSessionCredential

  func acquireSession() async throws -> DeviceSessionCredential { credential }
}

private final class PendingAppReportHTTPFixture: URLProtocol {
  static let scope = "10000000-0000-4000-8000-000000000001"
  static let bundle = "invalid.example.FixtureTool"
  private static let captures = Mutex<[Data]>([])

  static var posts: [Data] { captures.withLock { $0 } }

  static func reset() { captures.withLock { $0.removeAll() } }

  override static func canInit(with request: URLRequest) -> Bool { true }
  override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
          request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true
    else { return fail() }
    let status: Int
    let body: Data
    switch (request.httpMethod, url.path) {
    case ("GET", "/agent/v1/app-reporting/scope"):
      status = 200
      body = Data("""
        {"protocolVersion":1,"scopes":[{"scopeId":"\(Self.scope)","itemId":"20000000-0000-4000-8000-000000000001",
        "kind":"pending-app","bundleIdentifier":"\(Self.bundle)","targetVersion":"1.2.3","issuedAt":1797140000}],"nextAfter":null}
        """.utf8)
    case ("POST", "/agent/v1/app-reporting/pending-app"):
      guard let posted = request.httpBody ?? Self.readBody(request.httpBodyStream) else { return fail() }
      Self.captures.withLock { $0.append(posted) }
      status = 204
      body = Data()
    default:
      return fail()
    }
    guard let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
    ) else { return fail() }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private func fail() {
    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
  }

  private static func readBody(_ stream: InputStream?) -> Data? {
    guard let stream else { return nil }
    stream.open()
    defer { stream.close() }
    var buffer = [UInt8](repeating: 0, count: 1024)
    var data = Data()
    while data.count < DeviceAuthenticationV2Limits.authenticationIngressBytes {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count >= 0 else { return nil }
      if count == 0 { return data }
      data.append(contentsOf: buffer.prefix(count))
    }
    return nil
  }
}
