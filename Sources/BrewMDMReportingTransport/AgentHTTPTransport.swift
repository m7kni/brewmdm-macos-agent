import BrewMDMDeviceIdentity
import Foundation

public protocol AgentHTTPTransport: Sendable {
  func challenge(body: Data) async throws -> AgentHTTPResponse

  func session(body: Data, idempotencyKey: String) async throws -> AgentHTTPResponse

  func inventory(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func containment(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse
}

public extension AgentHTTPTransport {
  func containment(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
}

public struct AgentHTTPResponse: Equatable, Sendable {
  public let statusCode: Int
  public let retryAfter: String?
  public let body: Data

  public init(statusCode: Int, retryAfter: String?, body: Data) {
    self.statusCode = statusCode
    self.retryAfter = retryAfter
    self.body = body
  }
}

public enum AgentHTTPTransportError: Error, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  case invalidOrigin
  case invalidRequest
  case requestTooLarge
  case responseTooLarge
  case invalidResponse
  case transportFailed
  case cancelled

  public var description: String {
    switch self {
    case .invalidOrigin:
      "invalid-origin"
    case .invalidRequest:
      "invalid-request"
    case .requestTooLarge:
      "request-too-large"
    case .responseTooLarge:
      "response-too-large"
    case .invalidResponse:
      "invalid-response"
    case .transportFailed:
      "transport-failed"
    case .cancelled:
      "cancelled"
    }
  }

  public var debugDescription: String { description }
}
