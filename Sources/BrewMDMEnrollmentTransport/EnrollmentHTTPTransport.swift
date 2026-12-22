import BrewMDMDeviceIdentity
import Foundation

protocol EnrollmentHTTPTransport: Sendable {
  /// Fetch the independent Owner decision without sending any proposed values.
  func readerSelection(claimID: String, claimSecret: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse

  func preparePreauthorisedEnrollment(
    body: Data,
    reconcile: Bool
  ) async throws -> EnrollmentHTTPResponse

  func createClaim(body: Data) async throws -> EnrollmentHTTPResponse

  func provePreapproval(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret
  ) async throws -> EnrollmentHTTPResponse

  func claimChallenge(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret
  ) async throws -> EnrollmentHTTPResponse

  func completeEnrollment(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret,
    idempotencyKey: String
  ) async throws -> EnrollmentHTTPResponse
}

extension EnrollmentHTTPTransport {
  func readerSelection(claimID _: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
    throw EnrollmentHTTPTransportError.invalidRequest
  }

  func preparePreauthorisedEnrollment(
    body _: Data,
    reconcile _: Bool
  ) async throws -> EnrollmentHTTPResponse {
    throw EnrollmentHTTPTransportError.invalidRequest
  }
}

struct EnrollmentHTTPResponse: Equatable, Sendable {
  let statusCode: Int
  let retryAfter: String?
  let body: Data

  /// The server, or a load balancer in front of it, could not serve the request now.
  /// After a 502 or 504 the server may still have acted on it, so use this only
  /// where a repeat is safe.
  var isTemporarilyUnavailable: Bool { [429, 502, 503, 504].contains(statusCode) }
}

enum EnrollmentHTTPTransportError: Error, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  case invalidOrigin
  case invalidRequest
  case requestTooLarge
  case responseTooLarge
  case invalidResponse
  case transportFailedPostDispatch
  case cancelledPreDispatch
  case cancelledPostDispatch

  var description: String {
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
    case .transportFailedPostDispatch:
      "transport-failed-post-dispatch"
    case .cancelledPreDispatch:
      "cancelled-pre-dispatch"
    case .cancelledPostDispatch:
      "cancelled-post-dispatch"
    }
  }

  var debugDescription: String { description }
}
