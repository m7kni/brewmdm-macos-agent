import BrewMDMDeviceIdentity

package protocol PolicyHTTPTransport: Sendable {
  func policyTrustBootstrap(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func effectivePolicy(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse
}
