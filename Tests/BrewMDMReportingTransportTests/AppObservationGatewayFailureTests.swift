import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("App observation reporting behind a failing gateway")
struct AppObservationGatewayFailureTests {
  @Test("a gateway failure ends the pass as unavailable and keeps the scope", arguments: [502, 504])
  func gatewayFailureEndsObservationPass(_ status: Int) async throws {
    let scopeID = "10000000-0000-4000-8000-000000000001"
    let failure = AgentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())
    let page = AgentHTTPResponse(
      statusCode: 200, retryAfter: nil,
      body: Data("""
      {"protocolVersion":1,"nextAfter":null,"scopes":[{"scopeId":"\(scopeID)",
       "itemId":"20000000-0000-4000-8000-000000000001","kind":"pending-app",
       "bundleIdentifier":"example.invalid.NativeApp","targetVersion":"1.2.0","issuedAt":1797140000}]}
      """.utf8),
      contentType: "application/json", contentEncoding: nil, cacheControl: "no-store"
    )
    let generation = AppReportingEnrolmentGeneration(
      origin: "https://reporting-device.example.test",
      instanceID: "30000000-0000-4000-8000-000000000001",
      deviceID: "40000000-0000-4000-8000-000000000001",
      keyID: "50000000-0000-4000-8000-000000000001",
      deviceAuthorityVersion: 1, expectedPolicyKeyEpoch: 1
    )
    let client = AppObservationReportClient(
      currentGeneration: { generation },
      sessionAcquirer: GatewayTestSessions(),
      transport: GatewayTestTransport(scopes: [failure, page], receipt: failure),
      pendingAppObserver: GatewayTestObserver(),
      patcherProgressObserver: GatewayTestObserver(),
      now: { 1_797_140_120 }
    )

    #expect(try await client.reportOnce() == AppObservationReportPassSummary(disposition: .unavailable))
    #expect(try await client.reportOnce() == AppObservationReportPassSummary(disposition: .unavailable, scopesFetched: 1))
    #expect(await client.retainedScopeIdentifiers() == [scopeID])
  }
}

private struct GatewayTestSessions: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential { try .init(bytes: Data(0 ..< 32)) }
}

private struct GatewayTestObserver: PendingAppRunningStateObserving, AppAutoPatchProgressObserving {
  func observeRunningState(bundleIdentifier _: String, sampledAt: UInt64) -> PendingAppEvidenceV1 {
    PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .notRunning)
  }

  func observeProgress(target _: PatcherProgressScopeTarget, sampledAt _: UInt64) -> PatcherProgressEvidenceV1 {
    PatcherProgressEvidenceV1(result: .unknown)
  }
}

private actor GatewayTestTransport: AgentHTTPTransport {
  private var scopes: [AgentHTTPResponse]
  private let receipt: AgentHTTPResponse

  init(scopes: [AgentHTTPResponse], receipt: AgentHTTPResponse) {
    self.scopes = scopes
    self.receipt = receipt
  }

  func appReportingScope(after _: String?, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse {
    guard !scopes.isEmpty else { throw AgentHTTPTransportError.transportFailed }
    return scopes.removeFirst()
  }

  func pendingAppObservationReceipt(body _: Data, credential _: DeviceSessionCredential) -> AgentHTTPResponse {
    receipt
  }

  func challenge(body _: Data) throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
  func session(body _: Data, idempotencyKey _: String) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
  func inventory(body _: Data, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
}
