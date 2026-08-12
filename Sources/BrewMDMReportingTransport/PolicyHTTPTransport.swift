import BrewMDMDeviceIdentity
import Foundation

package protocol PolicyHTTPTransport: Sendable {
  func policyTrustBootstrap(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func effectivePolicy(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

}

package protocol PolicyApplicationAcknowledgementTransport: Sendable {
  func policyApplicationAcknowledgement(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse
}
