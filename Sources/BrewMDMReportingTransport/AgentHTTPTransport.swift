import BrewMDMDeviceIdentity
import Foundation

public protocol AgentHTTPTransport: Sendable {
  func challenge(body: Data) async throws -> AgentHTTPResponse

  func session(body: Data, idempotencyKey: String) async throws -> AgentHTTPResponse

  func inventory(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func dependencyEdges(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse
  func customAttributeDefinitions(credential: DeviceSessionCredential) async throws -> AgentHTTPResponse
  func customAttributeValues(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse

  func deviceFacts(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func runtimeSurfaceStatus(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func endpointLogStreamConfiguration(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func endpointLogBatch(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func containment(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func commandAnalytics(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func userOriginCommandAnalytics(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse
  func userOriginCommandAnalyticsStatus(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse

  func catalogueSelfInstall(
    body: Data,
    idempotencyKey: String,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func catalogue(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func catalogueRequest(
    body: Data,
    idempotencyKey: String,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func companionNotices(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse

  func companionNoticeReceipt(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse

  func managedCatalogueQuery(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse

  func managedCatalogueRequest(
    body: Data, idempotencyKey: String, credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func appReportingScope(
    after: String?,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func pendingAppObservationReceipt(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func patcherProgressObservationReceipt(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func definitionFileScope(
    after: String?,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func definitionFileReceipt(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse
}

extension AgentHTTPTransport {
  public func companionNotices(body _: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  public func companionNoticeReceipt(body _: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  public func managedCatalogueQuery(body _: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  public func managedCatalogueRequest(
    body _: Data, idempotencyKey _: String, credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  public func customAttributeDefinitions(credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
  public func customAttributeValues(body: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse { guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }; throw AgentHTTPTransportError.invalidRequest }
  public func dependencyEdges(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }
  public func deviceFacts(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }
  public func runtimeSurfaceStatus(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func endpointLogStreamConfiguration(
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  public func endpointLogBatch(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func containment(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  public func commandAnalytics(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func userOriginCommandAnalytics(body: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func userOriginCommandAnalyticsStatus(body: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func catalogueSelfInstall(
    body: Data,
    idempotencyKey _: String,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func catalogue(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func catalogueRequest(
    body: Data,
    idempotencyKey _: String,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func appReportingScope(
    after _: String?,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  public func pendingAppObservationReceipt(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func patcherProgressObservationReceipt(
    body: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    throw AgentHTTPTransportError.invalidRequest
  }

  public func definitionFileScope(
    after _: String?,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  public func definitionFileReceipt(
    body _: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
}

public struct AgentHTTPResponse: Equatable, Sendable {
  public let statusCode: Int
  public let retryAfter: String?
  public let contentType: String?
  public let contentEncoding: String?
  public let cacheControl: String?
  public let body: Data
  // Populated only for a successful effective-policy response.
  package let policyDelivery: PolicyDeliveryMetadata
  package let outputCategories: String?

  /// The server, or a load balancer in front of it, could not serve the request.
  /// After a 502 or 504 the server may still have acted on it, so use this only
  /// where a repeat is safe.
  var isServerUnavailable: Bool { [502, 503, 504].contains(statusCode) }

  /// As `isServerUnavailable`, or the server asked the agent to slow down.
  var isTemporarilyUnavailable: Bool { statusCode == 429 || isServerUnavailable }

  public init(
    statusCode: Int,
    retryAfter: String?,
    body: Data,
    contentType: String? = nil,
    contentEncoding: String? = nil,
    cacheControl: String? = nil
  ) {
    self.init(
      statusCode: statusCode, retryAfter: retryAfter, body: body,
      contentType: contentType, contentEncoding: contentEncoding, cacheControl: cacheControl,
      policyDelivery: .absent
    )
  }

  package init(
    statusCode: Int,
    retryAfter: String?,
    body: Data,
    contentType: String?,
    contentEncoding: String?,
    cacheControl: String?,
    policyDelivery: PolicyDeliveryMetadata,
    outputCategories: String? = nil
  ) {
    self.statusCode = statusCode
    self.retryAfter = retryAfter
    self.contentType = contentType
    self.contentEncoding = contentEncoding
    self.cacheControl = cacheControl
    self.outputCategories = outputCategories
    self.body = body
    self.policyDelivery = policyDelivery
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
