import BrewMDMDeviceIdentity
import Foundation

/// Independently confirmed by the claim authority, never decoded from a
/// proposed binding. A replacement installation gets a new occurrence even
/// when both MDM coordinates happen to be unchanged.
typealias ManualEnrollmentSelection = (occurrenceID: String, enrolmentID: String, authenticationGeneration: String)

protocol EnrollmentHTTPTransport: Sendable {
  /// Verify the current Owner selection and applied installation for this
  /// reservation. Only an unpaired claim returns nil. Fail on uncertainty,
  /// revocation or conflict; a preference is not an authority for this read.
  func verifiedManualSelection(
    claimID: String, claimSecret: DeviceClaimSecret, instanceID: String, deviceID: String, keyID: String
  ) async throws -> ManualEnrollmentSelection?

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
  // Transports without an independent selection source are ordinary-only.
  func verifiedManualSelection(
    claimID _: String, claimSecret _: DeviceClaimSecret, instanceID _: String, deviceID _: String, keyID _: String
  ) async throws -> ManualEnrollmentSelection? {
    nil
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
