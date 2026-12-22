import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Homebrew dependency edges report client")
struct HomebrewDependencyEdgesReportClientTests {
  @Test("a gateway failure leaves dependency edges for the next report", arguments: [502, 504])
  func gatewayFailureLeavesDependencyEdgesUnavailable(_ status: Int) async throws {
    let edges = try HomebrewDependencyEdgesProtocolV1.decode(Data(
      #"{"hashRevision":"brewmdm.homebrew-dependency-edges/v1","collectedAt":"2026-08-03T08:00:00Z","packages":[]}"#.utf8
    ))
    let transport = DependencyEdgesTestTransport(status: status)
    let client = HomebrewDependencyEdgesReportClient(
      collect: { edges },
      sessionAcquirer: DependencyEdgesTestSessions(),
      transport: transport
    )

    await #expect(throws: HomebrewDependencyEdgesReportError.unavailable) {
      try await client.report()
    }
    #expect(await transport.count == 1)
  }
}

private struct DependencyEdgesTestSessions: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential { try .init(bytes: Data(0 ..< 32)) }
}

private actor DependencyEdgesTestTransport: AgentHTTPTransport {
  private let status: Int
  private(set) var count = 0

  init(status: Int) { self.status = status }

  func dependencyEdges(body _: Data, credential _: DeviceSessionCredential) -> AgentHTTPResponse {
    count += 1
    return AgentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())
  }

  func challenge(body _: Data) throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
  func session(body _: Data, idempotencyKey _: String) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
  func inventory(body _: Data, credential _: DeviceSessionCredential) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
}
