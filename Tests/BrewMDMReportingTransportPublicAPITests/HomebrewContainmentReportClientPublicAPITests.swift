import BrewMDMDeviceIdentity
import BrewMDMProtocol
import BrewMDMReportingTransport
import Foundation
import Testing

@Suite("containment report client public API")
struct HomebrewContainmentReportClientPublicAPITests {
  @Test("the closed containment client surface is consumable")
  func publicSurface() throws {
    let session = PublicContainmentSession()
    let transport = PublicContainmentTransport()
    _ = HomebrewContainmentReportClient(sessionAcquirer: session, transport: transport)
    _ = HomebrewContainmentReportError.unavailable
    _ = HomebrewContainmentReportStatus.committed
    _ = HomebrewContainmentComplianceStatus.compliant
  }
}

private actor PublicContainmentSession: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential {
    try DeviceSessionCredential(bytes: Data(repeating: 0, count: 32))
  }
}

private actor PublicContainmentTransport: AgentHTTPTransport {
  func challenge(body: Data) throws -> AgentHTTPResponse {
    AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
  }

  func session(body: Data, idempotencyKey: String) throws -> AgentHTTPResponse {
    AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
  }

  func inventory(body: Data, credential: DeviceSessionCredential) throws -> AgentHTTPResponse {
    AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
  }
}
