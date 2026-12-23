import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("Upgrade safety status HTTP transport", .serialized)
struct UpgradeSafetyStatusTransportTests {
  @Test("posts canonical JSON to the upgrade-safety status route and verifies committed and replayed receipts")
  func reportsCommittedAndReplayedStatus() async throws {
    let statusBytes = try makeStatusBytes()
    let status = try UpgradeSafetyProtocolV1.decodeStatus(statusBytes)
    let receipt = try makeReceipt(for: status, acceptedAt: 1_800_000_050)
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))

    for (wireStatus, expectedReplayed) in [("committed", false), ("replayed", true)] {
      let responseBody = try makeResponseBody(status: wireStatus, receipt: receipt)
      UpgradeSafetyStubURLProtocol.reset(
        plan: .init(
          statusCode: 200,
          headers: [
            "Content-Type": "application/json",
            "Cache-Control": "no-store",
          ],
          body: responseBody
        )
      )
      defer { UpgradeSafetyStubURLProtocol.reset() }

      let outcome = try await transport.reportUpgradeSafetyStatus(
        statusBytes,
        credential: credential
      )

      #expect(outcome == .accepted(receipt, replayed: expectedReplayed))
      let request = try #require(UpgradeSafetyStubURLProtocol.capturedRequests().first)
      #expect(request.method == "POST")
      #expect(request.path == "/agent/v1/upgrade-safety/status")
      #expect(request.contentType == "application/json")
      #expect(request.contentEncoding == nil)
      #expect(request.idempotencyKey == nil)
      #expect(request.authorization?.hasPrefix("Bearer ") == true)
      #expect(request.body == statusBytes)
    }
  }

  @Test("maps 401 unauthorized, 409 conflict, and 410 expired cleanly")
  func mapsProtocolErrorStatusCodes() async throws {
    let statusBytes = try makeStatusBytes()
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))

    UpgradeSafetyStubURLProtocol.reset(plan: .init(statusCode: 401, headers: [:], body: Data()))
    await #expect(throws: AgentOperationAuthenticationError.unauthorized) {
      _ = try await transport.reportUpgradeSafetyStatus(statusBytes, credential: credential)
    }

    UpgradeSafetyStubURLProtocol.reset(
      plan: .init(
        statusCode: 409,
        headers: ["Content-Type": "application/json", "Cache-Control": "no-store"],
        body: Data(#"{"error":"upgrade-safety-conflict"}"#.utf8)
      )
    )
    let conflict = try await transport.reportUpgradeSafetyStatus(statusBytes, credential: credential)
    #expect(conflict == .conflict)

    UpgradeSafetyStubURLProtocol.reset(plan: .init(statusCode: 400, headers: [:], body: Data()))
    let judged = try await transport.reportUpgradeSafetyStatus(statusBytes, credential: credential)
    #expect(judged == .conflict)

    UpgradeSafetyStubURLProtocol.reset(
      plan: .init(
        statusCode: 410,
        headers: ["Content-Type": "application/json", "Cache-Control": "no-store"],
        body: Data(#"{"error":"upgrade-safety-replay-expired"}"#.utf8)
      )
    )
    let expired = try await transport.reportUpgradeSafetyStatus(statusBytes, credential: credential)
    #expect(expired == .expired)
    UpgradeSafetyStubURLProtocol.reset()
  }

  @Test("rejects invalid outbound status payloads before touching the network and rejects mismatched receipts")
  func rejectsInvalidPayloadAndMismatchedReceipt() async throws {
    let transport = try makeTransport()
    let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))

    UpgradeSafetyStubURLProtocol.reset(plan: .init(statusCode: 200, headers: [:], body: Data()))
    defer { UpgradeSafetyStubURLProtocol.reset() }

    await #expect(throws: AgentHTTPTransportError.invalidRequest) {
      _ = try await transport.reportUpgradeSafetyStatus(Data("{}".utf8), credential: credential)
    }
    #expect(UpgradeSafetyStubURLProtocol.capturedRequests().isEmpty)

    let statusBytes = try makeStatusBytes()
    let status = try UpgradeSafetyProtocolV1.decodeStatus(statusBytes)
    let mismatchedBytes = try makeStatusBytes(
      deferralID: "90000000-0000-4000-8000-000000000099"
    )
    let mismatchedStatus = try UpgradeSafetyProtocolV1.decodeStatus(mismatchedBytes)
    let wrongReceipt = try makeReceipt(for: mismatchedStatus, acceptedAt: 1_800_000_060)
    let wrongBody = try makeResponseBody(status: "committed", receipt: wrongReceipt)

    UpgradeSafetyStubURLProtocol.reset(
      plan: .init(
        statusCode: 200,
        headers: ["Content-Type": "application/json", "Cache-Control": "no-store"],
        body: wrongBody
      )
    )
    await #expect(throws: AgentHTTPTransportError.invalidResponse) {
      _ = try await transport.reportUpgradeSafetyStatus(statusBytes, credential: credential)
    }

    let validReceipt = try makeReceipt(for: status, acceptedAt: 1_800_000_060)
    let validBody = try makeResponseBody(status: "committed", receipt: validReceipt)
    UpgradeSafetyStubURLProtocol.reset(
      plan: .init(
        statusCode: 200,
        headers: ["Content-Type": "application/json"],
        body: validBody
      )
    )
    await #expect(throws: AgentHTTPTransportError.invalidResponse) {
      _ = try await transport.reportUpgradeSafetyStatus(statusBytes, credential: credential)
    }
  }

  private func makeTransport() throws -> URLSessionAgentHTTPTransport {
    try URLSessionAgentHTTPTransport(
      baseOrigin: try #require(URL(string: "https://upgrade-safety.example.invalid")),
      protocolClasses: [UpgradeSafetyStubURLProtocol.self]
    )
  }

  private func makeStatusBytes(
    deferralID: String = "10000000-0000-4000-8000-000000000010"
  ) throws -> Data {
    let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      Data(repeating: 0x22, count: 32)
    )
    let null = NSNull()
    var object: [String: Any] = [
      "schemaId": "urn:brewmdm:protocol:upgrade-safety-status:v1",
      "protocolVersion": UpgradeSafetyLimitsV1.protocolVersion,
      "deferralId": deferralID,
      "sequence": UInt64(0),
      "previousStatusDigest": null,
      "instanceId": "20000000-0000-4000-8000-000000000002",
      "deviceId": "30000000-0000-4000-8000-000000000003",
      "operationId": "40000000-0000-4000-8000-000000000004",
      "deliveryAttemptId": "50000000-0000-4000-8000-000000000005",
      "offerDigest": digest,
      "policyIdentity": [
        "effectiveRevision": UInt64(7),
        "authenticatedEnvelopeDigest": digest,
      ],
      "package": [
        "kind": "cask",
        "identity": "homebrew/cask/fixture-editor",
      ],
      "targetVersion": "2.1.0",
      "upgradeRequirementId": "60000000-0000-4000-8000-000000000006",
      "deadlineAt": UInt64(1_800_086_400),
      "deadlineDisposition": "not-reached",
      "state": "evaluating",
      "deferralCount": UInt64(0),
      "observedBlockingProcesses": null,
      "observedBlockingProcessCount": null,
      "observedAt": UInt64(1_800_000_000),
      "nextEvaluationAt": null,
      "notificationGraceStartedAt": null,
      "operationStartReceiptAcceptedAt": null,
    ]
    let preimage = try JSONSerialization.data(
      withJSONObject: object,
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
    object["statusDigest"] = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: preimage))
    )
    return try JSONSerialization.data(
      withJSONObject: object,
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
  }

  private func makeReceipt(
    for status: UpgradeSafetyStatusV1,
    acceptedAt: UInt64
  ) throws -> UpgradeSafetyReceiptV1 {
    var object: [String: Any] = [
      "schemaId": "urn:brewmdm:protocol:upgrade-safety-receipt:v1",
      "protocolVersion": UpgradeSafetyLimitsV1.protocolVersion,
      "deferralId": status.deferralId,
      "sequence": status.sequence,
      "statusDigest": status.statusDigest,
      "acceptedState": status.state.rawValue,
      "acceptedAt": acceptedAt,
    ]
    let preimage = try JSONSerialization.data(
      withJSONObject: object,
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
    object["receiptDigest"] = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: preimage))
    )
    let raw = try JSONSerialization.data(
      withJSONObject: object,
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
    return try UpgradeSafetyProtocolV1.decodeReceipt(raw)
  }

  private func makeResponseBody(
    status: String,
    receipt: UpgradeSafetyReceiptV1
  ) throws -> Data {
    let receiptData = try JSONEncoder().encode(receipt)
    let receiptObject = try #require(
      JSONSerialization.jsonObject(with: receiptData) as? [String: Any]
    )
    return try JSONSerialization.data(
      withJSONObject: [
        "status": status,
        "receipt": receiptObject,
      ],
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
  }
}

private struct UpgradeSafetyStubPlan: Sendable {
  let statusCode: Int
  let headers: [String: String]
  let body: Data
}

private struct UpgradeSafetyCapturedRequest: Sendable {
  let method: String
  let path: String
  let contentType: String?
  let contentEncoding: String?
  let idempotencyKey: String?
  let authorization: String?
  let body: Data
}

private struct UpgradeSafetyStubState: Sendable {
  var plan = UpgradeSafetyStubPlan(statusCode: 500, headers: [:], body: Data())
  var requests: [UpgradeSafetyCapturedRequest] = []
}

private final class UpgradeSafetyStubURLProtocol: URLProtocol {
  private static let state = Mutex(UpgradeSafetyStubState())

  static func reset(
    plan: UpgradeSafetyStubPlan = .init(statusCode: 500, headers: [:], body: Data())
  ) {
    state.withLock {
      $0.plan = plan
      $0.requests = []
    }
  }

  static func capturedRequests() -> [UpgradeSafetyCapturedRequest] {
    state.withLock { $0.requests }
  }

  override static func canInit(with _: URLRequest) -> Bool { true }
  override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let body = Self.readBody(from: request)
    let captured = UpgradeSafetyCapturedRequest(
      method: request.httpMethod ?? "",
      path: request.url?.path ?? "",
      contentType: request.value(forHTTPHeaderField: "Content-Type"),
      contentEncoding: request.value(forHTTPHeaderField: "Content-Encoding"),
      idempotencyKey: request.value(forHTTPHeaderField: "Idempotency-Key"),
      authorization: request.value(forHTTPHeaderField: "Authorization"),
      body: body
    )
    let plan = Self.state.withLock { value in
      value.requests.append(captured)
      return value.plan
    }
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: plan.statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: plan.headers
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !plan.body.isEmpty {
      client?.urlProtocol(self, didLoad: plan.body)
    }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private static func readBody(from request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let readCount = stream.read(&buffer, maxLength: buffer.count)
      if readCount <= 0 { break }
      data.append(buffer, count: readCount)
    }
    return data
  }
}
