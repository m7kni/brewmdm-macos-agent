import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization

typealias AgentWebSocketConnectionFactory =
  @Sendable (
    _ request: URLRequest,
    _ configuration: URLSessionConfiguration,
    _ maximumMessageSize: Int
  ) -> any AgentWebSocketConnection

protocol AgentWebSocketConnection: Sendable {
  func receive() async throws -> URLSessionWebSocketTask.Message

  /// `BrewMDM-Output-Categories` as the upgrade response carried it.
  var outputCategories: String? { get }

  func close(
    with code: URLSessionWebSocketTask.CloseCode,
    cancelPendingTasks: Bool
  )
}

enum AgentWebSocketConnectionError: Error, Sendable {
  case invalidResponse
  case unauthorized
}

enum AgentWebSocketReceiveFailureDisposition: Equatable, Sendable {
  case invalidResponse
  case transportFailed
  case unauthorized
}

package enum AgentOperationAuthenticationError: Error, Equatable, Sendable {
  case unauthorized
}

/// The server judged an operation or command report and refused it.
package enum AgentOperationReportRefusedError: Error, Equatable, Sendable {
  case refused
}

public struct URLSessionAgentHTTPTransport: AgentHTTPTransport, PolicyHTTPTransport,
  PolicyApplicationAcknowledgementTransport, VersionLockApplicationReceiptTransport
{
  private static let challengePath = "/agent/v1/authentication/challenges"
  private static let sessionPath = "/agent/v1/authentication/session"
  private static let inventoryPath = "/agent/v1/inventory/homebrew/snapshots"
  private static let dependencyEdgesPath = "/api/v1/agent/dependency-edges"
  private static let customAttributesPath = "/api/v1/agent/custom-attributes"
  private static let deviceFactsPath = "/agent/v1/device-facts"
  private static let appReportingScopePath = "/agent/v1/app-reporting/scope"
  private static let appReportingPendingPath = "/agent/v1/app-reporting/pending-app"
  private static let appReportingPatcherPath = "/agent/v1/app-reporting/patcher-progress"
  private static let definitionFileScopePath = "/agent/v1/app-reporting/definition-files/scope"
  private static let definitionFileReceiptPath = "/agent/v1/app-reporting/definition-files"
  private static let runtimeSurfaceStatusPath = "/agent/v1/runtime-surface-status"
  private static let endpointLogStreamConfigurationPath =
    "/agent/v1/endpoint-log-stream/configuration"
  private static let endpointLogBatchPath = "/agent/v1/endpoint-log-stream/batches"
  private static let scriptReadinessPath = "/agent/v1/scripts/results"
  private static let containmentPath = "/agent/v1/policy/homebrew/containment-reports"
  private static let commandAnalyticsPath = "/agent/v1/command-analytics"
  private static let userOriginCommandAnalyticsPath = "/agent/v1/command-analytics/user-origin"
  private static let userOriginCommandAnalyticsStatusPath = "/agent/v1/command-analytics/user-origin/status"
  private static let catalogueSelfInstallPath = "/agent/v1/catalogue/self-installs"
  private static let cataloguePath = "/agent/v1/catalogue/query"
  private static let catalogueRequestPath = "/agent/v1/catalogue/requests"
  private static let managedCatalogueQueryPath = "/agent/v1/catalogue/managed-items/query"
  private static let managedCatalogueRequestPath = "/agent/v1/catalogue/managed-items/requests"
  private static let setupProgressPath = "/agent/v1/setup-progress"
  private static let policyTrustBootstrapPath = "/agent/v1/policy/trust-bootstrap"
  private static let effectivePolicyPath = "/agent/v1/policy/effective"
  private static let policyApplicationAcknowledgementsPath =
    "/agent/v1/policy/application-acknowledgements"
  private static let versionLockApplicationReceiptsPath =
    "/agent/v1/version-lock/application-receipts"
  private static let operationPollPath = "/agent/v1/operations/poll"
  private static let commandOfferPath = "/api/v1/agent/commands"
  private static let endpointSecretsPath = "/api/v1/agent/endpoint-secrets"
  private static let mirrorAssignmentPath = "/agent/v1/homebrew-mirror-assignment/effective"
  private static let mirrorAssignmentReceiptsPath = "/agent/v1/homebrew-mirror-assignment/receipts"
  private static let mirrorArtefactOffersPath = "/agent/v1/homebrew-mirror-artefact-offers"
  private static let mirrorArtefactAdmissionGrantsPath = "/agent/v1/homebrew-mirror-artefact-admission-grants"
  private static let candidateLicenceEvidencePath =
    "/api/v1/agent/install-candidate-licence-evidence"
  private static let operationStreamPath = "/agent/v1/operations/stream"
  private static let controlBodyLimit = DeviceAuthenticationV2Limits.authenticationIngressBytes
  private static let inventoryBodyLimit = HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes
  private static let dependencyEdgesBodyLimit = Int(HomebrewDependencyEdgesLimitsV1.outerIngressBytes)
  private static let customAttributesBodyLimit = Int(CustomAttributesLimitsV1.outerIngressBytes)
  private static let deviceFactsBodyLimit = Int(DeviceFactsLimitsV1.outerIngressBytes)
  private static let appReportingScopeResponseBodyLimit = 256 * 1024
  private static let runtimeSurfaceStatusBodyLimit = RuntimeSurfaceStatusProtocolV1.maximumDocumentBytes
  private static let endpointLogStreamBodyLimit = Int(EndpointLogStreamLimitsV1.outerIngressBytes)
  private static let containmentBodyLimit = Int(HomebrewContainmentReportV1Limits.ingressBytes)
  private static let commandAnalyticsBodyLimit = Int(BrewCommandTelemetryLimitsV1.outerIngressBytes)
  static let responseBodyLimit = DeviceAuthenticationV2Limits.authenticationIngressBytes
  private static let policyResponseBodyLimit = EffectivePolicyV2Generated.outerIngressBytes
  private static let policyApplicationAcknowledgementBodyLimit = Int(
    PolicyApplicationAcknowledgementLimitsV1.outerIngressBytes
  )
  private static let versionLockApplicationReceiptBodyLimit = Int(
    VersionLockVisibilityLimitsV1.receiptIngressBytes
  )
  private static let operationOfferBodyLimit = Int(OperationTransportLimitsV1.offerIngressBytes)
  private static let operationMessageBodyLimit = min(
    Int(CommandLimitsV1.ingressBytes), Int(OperationTransportLimitsV1.messageIngressBytes)
  )
  private static let operationOutputBodyLimit = Int(OperationOutputLimitsV1.ingressBytes)
  /// The wall-clock ceiling this transport allows one agent request, end to end.
  /// Named because callers outside the transport bound themselves by it; it is
  /// the single source of truth for both default parameters below.
  package static let defaultResourceTimeoutInterval: TimeInterval = 60
  private static let operationPollTimeout = TimeInterval(
    OperationTransportLimitsV1.longPollWaitSeconds + OperationTransportLimitsV1.recoveryPollSeconds
  )
  private static let operationMessageTimeout = TimeInterval(
    OperationTransportLimitsV1.offerLeaseSeconds)

  private let baseOrigin: URL
  private let httpSessions = AgentHTTPSessions()
  private let protocolClasses: [AnyClass]?
  private let webSocketConnectionFactory: AgentWebSocketConnectionFactory
  private let configureSession: @Sendable (URLSessionConfiguration) -> Void
  /// Where an offer response's named output categories are kept for the capture.
  package var serverOutputCategories = ServerOutputCategories.shared

  public init(baseOrigin: URL) throws {
    try self.init(
      baseOrigin: baseOrigin,
      protocolClasses: nil,
      webSocketConnectionFactory: Self.makeWebSocketConnection
    )
  }

  init(baseOrigin: URL, configureSession: @escaping @Sendable (URLSessionConfiguration) -> Void) throws {
    try self.init(
      baseOrigin: baseOrigin,
      protocolClasses: nil,
      webSocketConnectionFactory: Self.makeWebSocketConnection,
      configureSession: configureSession
    )
  }

  init(baseOrigin: URL, protocolClasses: [AnyClass]) throws {
    try self.init(
      baseOrigin: baseOrigin,
      protocolClasses: Optional(protocolClasses),
      webSocketConnectionFactory: Self.makeWebSocketConnection
    )
  }

  init(
    baseOrigin: URL,
    protocolClasses: [AnyClass],
    webSocketConnectionFactory: @escaping AgentWebSocketConnectionFactory
  ) throws {
    try self.init(
      baseOrigin: baseOrigin,
      protocolClasses: Optional(protocolClasses),
      webSocketConnectionFactory: webSocketConnectionFactory
    )
  }

  private init(
    baseOrigin: URL,
    protocolClasses: [AnyClass]?,
    webSocketConnectionFactory: @escaping AgentWebSocketConnectionFactory,
    configureSession: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in }
  ) throws {
    guard Self.isExactHTTPSOrigin(baseOrigin) else {
      throw AgentHTTPTransportError.invalidOrigin
    }
    self.baseOrigin = baseOrigin
    self.protocolClasses = protocolClasses
    self.webSocketConnectionFactory = webSocketConnectionFactory
    self.configureSession = configureSession
  }

  public func challenge(body: Data) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.controlBodyLimit,
      path: Self.challengePath,
      idempotencyKey: nil,
      credential: nil
    )
  }

  public func session(body: Data, idempotencyKey: String) async throws -> AgentHTTPResponse {
    guard Self.isCanonicalIdempotencyKey(idempotencyKey) else {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try await send(
      body: body,
      bodyLimit: Self.controlBodyLimit,
      path: Self.sessionPath,
      idempotencyKey: idempotencyKey,
      credential: nil
    )
  }

  public func inventory(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.inventoryBodyLimit,
      path: Self.inventoryPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func dependencyEdges(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.dependencyEdgesBodyLimit,
      path: Self.dependencyEdgesPath,
      idempotencyKey: nil,
      credential: credential
    )
  }
  public func customAttributeDefinitions(credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Self.customAttributesBodyLimit,
      path: Self.customAttributesPath,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
  }
  public func customAttributeValues(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await send(body: body, bodyLimit: Self.customAttributesBodyLimit, path: Self.customAttributesPath, idempotencyKey: nil, credential: credential)
  }

  public func deviceFacts(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.deviceFactsBodyLimit,
      path: Self.deviceFactsPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func appReportingScope(
    after: String?,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    var queryItems: [URLQueryItem] = []
    if let after {
      guard Self.isCanonicalNonNilUUID(after) else {
        throw AgentHTTPTransportError.invalidRequest
      }
      queryItems = [URLQueryItem(name: "after", value: after)]
    }
    return try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Self.appReportingScopeResponseBodyLimit,
      path: Self.appReportingScopePath,
      queryItems: queryItems,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func pendingAppObservationReceipt(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard body.count <= Self.controlBodyLimit else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    do {
      _ = try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(body)
    } catch {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try await send(
      body: body,
      bodyLimit: Self.controlBodyLimit,
      responseBodyLimit: Self.responseBodyLimit,
      path: Self.appReportingPendingPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func patcherProgressObservationReceipt(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard body.count <= Self.controlBodyLimit else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    guard (try? AppObservationReceiptsProtocolV1.decodePatcherProgressReceiptV2(body)) != nil
      || (try? AppObservationReceiptsProtocolV1.decodePatcherProgressReceipt(body)) != nil
    else {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try await send(
      body: body,
      bodyLimit: Self.controlBodyLimit,
      responseBodyLimit: Self.responseBodyLimit,
      path: Self.appReportingPatcherPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func definitionFileScope(
    after: String?,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    var queryItems: [URLQueryItem] = []
    if let after {
      guard Self.isCanonicalNonNilUUID(after) else {
        throw AgentHTTPTransportError.invalidRequest
      }
      queryItems = [URLQueryItem(name: "after", value: after)]
    }
    return try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Int(DefinitionFilesLimitsV1.scopePageBytes),
      path: Self.definitionFileScopePath,
      queryItems: queryItems,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func definitionFileReceipt(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard body.count <= Self.controlBodyLimit else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    do {
      _ = try DefinitionFilesProtocolV1.decodeReceipt(body)
    } catch {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try await send(
      body: body,
      bodyLimit: Self.controlBodyLimit,
      responseBodyLimit: Self.responseBodyLimit,
      path: Self.definitionFileReceiptPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func runtimeSurfaceStatus(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.runtimeSurfaceStatusBodyLimit,
      responseBodyLimit: Self.runtimeSurfaceStatusBodyLimit,
      path: Self.runtimeSurfaceStatusPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func endpointLogStreamConfiguration(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      method: "GET",
      body: Data(),
      bodyLimit: 0,
      responseBodyLimit: Self.endpointLogStreamBodyLimit,
      path: Self.endpointLogStreamConfigurationPath,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func endpointLogBatch(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard !body.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
    return try await send(
      body: body,
      bodyLimit: Self.endpointLogStreamBodyLimit,
      responseBodyLimit: Self.endpointLogStreamBodyLimit,
      path: Self.endpointLogBatchPath,
      contentEncoding: "gzip",
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func containment(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.containmentBodyLimit,
      responseBodyLimit: Self.containmentBodyLimit,
      path: Self.containmentPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func commandAnalytics(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.commandAnalyticsBodyLimit,
      responseBodyLimit: 0,
      path: Self.commandAnalyticsPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func userOriginCommandAnalytics(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await send(body: body, bodyLimit: Self.commandAnalyticsBodyLimit, responseBodyLimit: 0, path: Self.userOriginCommandAnalyticsPath, idempotencyKey: nil, credential: credential)
  }

  public func userOriginCommandAnalyticsStatus(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await send(method: "PUT", body: body, bodyLimit: 64, responseBodyLimit: 0, path: Self.userOriginCommandAnalyticsStatusPath, idempotencyKey: nil, credential: credential)
  }

  public func catalogueSelfInstall(
    body: Data,
    idempotencyKey: String,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard Self.isCanonicalIdempotencyKey(idempotencyKey) else {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try await send(
      body: body,
      bodyLimit: Self.operationMessageBodyLimit,
      responseBodyLimit: Self.operationMessageBodyLimit,
      path: Self.catalogueSelfInstallPath,
      idempotencyKey: idempotencyKey,
      credential: credential
    )
  }

  public func catalogue(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.operationMessageBodyLimit,
      responseBodyLimit: Self.operationMessageBodyLimit,
      path: Self.cataloguePath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func catalogueRequest(
    body: Data,
    idempotencyKey: String,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard Self.isCanonicalIdempotencyKey(idempotencyKey) else {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try await send(
      body: body,
      bodyLimit: Self.operationMessageBodyLimit,
      responseBodyLimit: Self.operationMessageBodyLimit,
      path: Self.catalogueRequestPath,
      idempotencyKey: idempotencyKey,
      credential: credential
    )
  }

  package func pendingNativeUpdates(credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await send(
      method: "GET", body: nil, bodyLimit: nil,
      responseBodyLimit: Int(CompanionNoticesLimitsV1.responseBytes),
      path: "/agent/v1/notices/pending-native-updates", sendsJSON: false,
      idempotencyKey: nil, credential: credential
    )
  }

  public func companionNotices(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await sendNotice(body, path: "/agent/v1/notices/query", credential: credential)
  }

  public func companionNoticeReceipt(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await sendNotice(body, path: "/agent/v1/notices/receipts", credential: credential)
  }

  private func sendNotice(
    _ body: Data, path: String, credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Int(DeviceAuthenticationV2Limits.authenticationIngressBytes),
      responseBodyLimit: Int(CompanionNoticesLimitsV1.responseBytes),
      path: path,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func managedCatalogueQuery(body: Data, credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: 2048,
      responseBodyLimit: max(
        CatalogueLimitsV1.managedPageV2ResponseBytesMaximum, CatalogueLimitsV1.managedPageV3ResponseBytesMaximum,
        CatalogueLimitsV1.managedPageV4ResponseBytesMaximum),
      path: Self.managedCatalogueQueryPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  public func managedCatalogueRequest(
    body: Data, idempotencyKey: String, credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    guard Self.isCanonicalIdempotencyKey(idempotencyKey) else {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try await send(
      body: body,
      bodyLimit: 2048,
      responseBodyLimit: 32 * 1024,
      path: Self.managedCatalogueRequestPath,
      idempotencyKey: idempotencyKey,
      credential: credential
    )
  }

  package func setupProgress(credential: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      path: Self.setupProgressPath,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
  }

  package func policyTrustBootstrap(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      method: "POST",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Self.policyResponseBodyLimit,
      path: Self.policyTrustBootstrapPath,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
  }

  package func effectivePolicy(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Self.policyResponseBodyLimit,
      path: Self.effectivePolicyPath,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
  }

  package func policyApplicationAcknowledgement(
    body: Data,
    deliveryID: PolicyDeliveryID?,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    try await send(
      body: body,
      bodyLimit: Self.policyApplicationAcknowledgementBodyLimit,
      responseBodyLimit: Self.policyApplicationAcknowledgementBodyLimit,
      path: Self.policyApplicationAcknowledgementsPath,
      idempotencyKey: nil,
      credential: credential,
      policyDeliveryID: deliveryID
    )
  }

  package func versionLockApplicationReceipt(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    _ = try VersionLockProtocolV1.decodeReceipt(body)
    return try await send(
      body: body,
      bodyLimit: Self.versionLockApplicationReceiptBodyLimit,
      responseBodyLimit: Self.versionLockApplicationReceiptBodyLimit,
      path: Self.versionLockApplicationReceiptsPath,
      idempotencyKey: nil,
      credential: credential
    )
  }

  package func longPollOperationOffer(
    credential: DeviceSessionCredential
  ) async throws -> Data? {
    let response = try await send(
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Self.operationOfferBodyLimit,
      path: Self.operationPollPath,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential,
      timeoutInterval: Self.operationPollTimeout,
      resourceTimeoutInterval: Self.operationPollTimeout
    )
    if response.statusCode == 200 || response.statusCode == 204 {
      serverOutputCategories.record(response.outputCategories)
    }
    switch response.statusCode {
    case 200:
      return response.body
    case 204 where response.body.isEmpty:
      return nil
    case 204 where response.body.isEmpty:
      return nil
    case 401:
      throw AgentOperationAuthenticationError.unauthorized
    default:
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  // The command route is intentionally an ordinary authenticated GET.  Its
  // 200 response is always a strict command offer; 204 is the frozen empty
  // response and is represented locally as no offer.
  package func commandOffer(
    credential: DeviceSessionCredential
  ) async throws -> Data? {
    let response = try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Self.operationOfferBodyLimit,
      path: Self.commandOfferPath,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential,
      timeoutInterval: Self.operationMessageTimeout,
      resourceTimeoutInterval: Self.operationMessageTimeout
    )
    switch response.statusCode {
    case 200:
      return response.body
    case 204 where response.body.isEmpty:
      return nil
    case 401:
      throw AgentOperationAuthenticationError.unauthorized
    default:
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  /// The device's current mirror assignment, or nil when it has none (204).
  package func mirrorAssignment(credential: DeviceSessionCredential) async throws -> Data? {
    let response = try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Int(HomebrewMirrorAssignmentLimitsV1.assignmentIngressBytes),
      path: Self.mirrorAssignmentPath,
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
    guard response.contentEncoding == nil else { throw AgentHTTPTransportError.invalidResponse }
    switch response.statusCode {
    case 200 where response.contentType == "application/json":
      _ = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(response.body)
      return response.body
    case 204 where response.body.isEmpty:
      return nil
    case 401:
      throw AgentOperationAuthenticationError.unauthorized
    default:
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  /// Posts a retention receipt (receipt: true) or an effective-state report.
  package func mirrorAssignmentEvent(
    _ body: Data,
    receipt: Bool,
    credential: DeviceSessionCredential
  ) async throws {
    let response = try await send(
      body: body,
      bodyLimit: Int(HomebrewMirrorAssignmentLimitsV1.reportIngressBytes),
      path: receipt ? Self.mirrorAssignmentReceiptsPath : Self.mirrorAssignmentPath,
      idempotencyKey: nil,
      credential: credential
    )
    switch response.statusCode {
    case 204:
      return
    case 401:
      throw AgentOperationAuthenticationError.unauthorized
    default:
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  /// The admission record for a remote formula operation, or nil when the
  /// control plane refused (409).
  package func mirrorArtefactOffer(
    _ body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data? {
    _ = try HomebrewMirrorArtefactAdmissionProtocolV1.decodeOfferRequest(body)
    let response = try await send(
      body: body,
      bodyLimit: Int(HomebrewMirrorArtefactAdmissionLimitsV1.ingressBytes),
      responseBodyLimit: Int(HomebrewMirrorArtefactAdmissionLimitsV1.ingressBytes),
      path: Self.mirrorArtefactOffersPath,
      idempotencyKey: nil,
      credential: credential
    )
    switch response.statusCode {
    case 200 where response.contentType == "application/json" && response.contentEncoding == nil && response.cacheControl == "no-store":
      _ = try HomebrewMirrorArtefactAdmissionProtocolV1.decodeAdmission(response.body)
      return response.body
    case 409:
      return nil
    case 401:
      throw AgentOperationAuthenticationError.unauthorized
    default:
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  /// A strictly decoded grant, not yet trusted, or nil for a refusal (409).
  /// The unsigned admission route never authorises this client.
  package func mirrorArtefactAdmission(
    _ body: Data,
    credential: DeviceSessionCredential
  ) async throws -> HomebrewMirrorArtefactAdmissionGrantV1? {
    _ = try HomebrewMirrorArtefactAdmissionProtocolV1.decodeAdmission(body)
    let response = try await send(
      body: body,
      bodyLimit: Int(HomebrewMirrorArtefactAdmissionLimitsV1.ingressBytes),
      responseBodyLimit: Int(HomebrewMirrorArtefactAdmissionGrantLimitsV1.ingressBytes),
      path: Self.mirrorArtefactAdmissionGrantsPath,
      idempotencyKey: nil,
      credential: credential
    )
    switch response.statusCode {
    case 200 where response.contentType == "application/json"
      && response.contentEncoding == nil && response.cacheControl == "no-store":
      return try HomebrewMirrorArtefactAdmissionGrantProtocolV1.decode(response.body)
    case 409:
      return nil
    case 401:
      throw AgentOperationAuthenticationError.unauthorized
    default:
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  package func endpointSecretDelivery(
    operationID: String,
    deliveryAttemptID: String,
    offerDigest: String,
    credential: DeviceSessionCredential
  ) async throws -> Data? {
    let response = try await send(
      method: "GET",
      body: nil,
      bodyLimit: nil,
      responseBodyLimit: Int(EndpointSecretLimitsV1.outerIngressBytes),
      path: Self.endpointSecretsPath,
      queryItems: [
        URLQueryItem(name: "operationId", value: operationID),
        URLQueryItem(name: "deliveryAttemptId", value: deliveryAttemptID),
        URLQueryItem(name: "offerDigest", value: offerDigest),
      ],
      sendsJSON: false,
      idempotencyKey: nil,
      credential: credential
    )
    guard response.contentEncoding == nil, response.cacheControl == "no-store" else {
      throw AgentHTTPTransportError.invalidResponse
    }
    switch response.statusCode {
    case 200 where response.contentType == "application/json":
      _ = try EndpointSecretProtocolV1.decodeDelivery(response.body)
      return response.body
    case 204 where response.body.isEmpty:
      return nil
    case 401:
      throw AgentOperationAuthenticationError.unauthorized
    default:
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  package func endpointSecretReceipt(
    _ body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    _ = try EndpointSecretProtocolV1.decodeReceipt(body)
    let response = try await send(
      body: body,
      bodyLimit: Int(EndpointSecretLimitsV1.outerIngressBytes),
      responseBodyLimit: Int(EndpointSecretLimitsV1.outerIngressBytes),
      path: Self.endpointSecretsPath,
      idempotencyKey: nil,
      credential: credential
    )
    guard response.statusCode == 200,
          response.contentType == "application/json",
          response.contentEncoding == nil,
          response.cacheControl == "no-store"
    else {
      if response.statusCode == 401 { throw AgentOperationAuthenticationError.unauthorized }
      throw AgentHTTPTransportError.invalidResponse
    }
    _ = try EndpointSecretProtocolV1.decodeReceipt(response.body)
    return response.body
  }

  package func reportInstallCandidateLicenceEvidence(
    _ body: Data,
    credential: DeviceSessionCredential
  ) async throws {
    _ = try LicenceEvidenceProtocolV1.decode(body)
    let response = try await send(
      body: body,
      bodyLimit: Int(InstallCandidateLicenceLimitsV1.outerIngressBytes),
      responseBodyLimit: Int(InstallCandidateLicenceLimitsV1.outerIngressBytes),
      path: Self.candidateLicenceEvidencePath,
      idempotencyKey: nil,
      credential: credential
    )
    guard response.statusCode == 200,
          response.contentType == "application/json",
          response.contentEncoding == nil,
          response.cacheControl == "no-store",
          !response.body.isEmpty
    else {
      if response.statusCode == 401 { throw AgentOperationAuthenticationError.unauthorized }
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  package func webSocketOperationOffer(
    credential: DeviceSessionCredential
  ) async throws -> Data {
    guard !Task.isCancelled else {
      throw AgentHTTPTransportError.cancelled
    }

    var request = URLRequest(url: webSocketEndpoint(path: Self.operationStreamPath))
    request.httpMethod = "GET"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let token = credential.withUnsafeBytes {
      Data($0).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    }
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

    let configuration = Self.makeConfiguration(protocolClasses: nil)
    configureSession(configuration)
    let connection = webSocketConnectionFactory(request, configuration, Self.operationOfferBodyLimit)

    do {
      let message = try await withTaskCancellationHandler {
        try await connection.receive()
      } onCancel: {
        connection.close(with: .goingAway, cancelPendingTasks: true)
      }
      guard !Task.isCancelled else {
        throw AgentHTTPTransportError.cancelled
      }

      switch message {
      case .string(let text):
        let body = Data(text.utf8)
        guard body.count <= Self.operationOfferBodyLimit else {
          throw AgentHTTPTransportError.responseTooLarge
        }
        serverOutputCategories.record(connection.outputCategories)
        connection.close(with: .normalClosure, cancelPendingTasks: false)
        return body
      case .data:
        connection.close(with: .unsupportedData, cancelPendingTasks: false)
        throw AgentHTTPTransportError.invalidResponse
      @unknown default:
        throw AgentHTTPTransportError.invalidResponse
      }
    } catch AgentWebSocketConnectionError.unauthorized {
      connection.close(with: .protocolError, cancelPendingTasks: true)
      throw AgentOperationAuthenticationError.unauthorized
    } catch AgentWebSocketConnectionError.invalidResponse {
      connection.close(with: .protocolError, cancelPendingTasks: true)
      throw AgentHTTPTransportError.invalidResponse
    } catch let error as AgentHTTPTransportError {
      connection.close(
        with: Self.webSocketCloseCode(for: error),
        cancelPendingTasks: error == .cancelled
      )
      throw error
    } catch is CancellationError {
      connection.close(with: .goingAway, cancelPendingTasks: true)
      throw AgentHTTPTransportError.cancelled
    } catch {
      if Task.isCancelled {
        connection.close(with: .goingAway, cancelPendingTasks: true)
        throw AgentHTTPTransportError.cancelled
      }
      connection.close(with: .protocolError, cancelPendingTasks: true)
      throw AgentHTTPTransportError.transportFailed
    }
  }

  package func acknowledgeOperation(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    let request = try strictAcknowledgementRequest(body)
    return try await sendOperationReceipt(
      body: body,
      operationID: request.operationId,
      routeSuffix: "acknowledgements",
      bodyLimit: Self.operationMessageBodyLimit,
      credential: credential
    )
  }

  package func startOperation(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    let request = try strictStartRequest(body)
    return try await sendOperationReceipt(
      body: body,
      operationID: request.operationId,
      routeSuffix: "starts",
      bodyLimit: Self.operationMessageBodyLimit,
      credential: credential
    )
  }

  package func sendOperationOutputChunk(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    let chunk = try strictOutputChunk(body)
    return try await sendOperationReceipt(
      body: body,
      operationID: chunk.operationId,
      routeSuffix: "output-chunks",
      bodyLimit: Self.operationOutputBodyLimit,
      credential: credential
    )
  }

  package func sendOperationResult(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    let operationID = try strictResult(body)
    return try await sendOperationReceipt(
      body: body,
      operationID: operationID,
      routeSuffix: "results",
      bodyLimit: Self.operationMessageBodyLimit,
      credential: credential
    )
  }

  package func sendCommandResult(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    _ = try strictCommandResult(body)
    let response = try await send(
      body: body,
      bodyLimit: Self.operationMessageBodyLimit,
      responseBodyLimit: Self.operationMessageBodyLimit,
      path: Self.commandOfferPath,
      idempotencyKey: nil,
      credential: credential,
      timeoutInterval: Self.operationMessageTimeout,
      resourceTimeoutInterval: Self.operationMessageTimeout
    )
    return try Self.commandReportReply(response)
  }

  package func sendCommandOutputChunk(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    _ = try strictOutputChunk(body)
    return try await sendCommandMessage(body: body, credential: credential)
  }

  package func sendCommandFailure(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    _ = try strictFailure(body)
    return try await sendCommandMessage(body: body, credential: credential)
  }

  private func sendCommandMessage(
    body: Data, credential: DeviceSessionCredential
  ) async throws -> Data {
    let response = try await send(
      body: body, bodyLimit: Self.operationMessageBodyLimit,
      responseBodyLimit: Self.operationMessageBodyLimit, path: Self.commandOfferPath,
      idempotencyKey: nil, credential: credential,
      timeoutInterval: Self.operationMessageTimeout,
      resourceTimeoutInterval: Self.operationMessageTimeout
    )
    return try Self.commandReportReply(response)
  }

  private static func commandReportReply(_ response: AgentHTTPResponse) throws -> Data {
    if response.statusCode == 401 { throw AgentOperationAuthenticationError.unauthorized }
    if response.statusCode == 400 { throw AgentOperationReportRefusedError.refused }
    guard response.statusCode == 200 else { throw AgentHTTPTransportError.invalidResponse }
    return response.body
  }

  package func sendOperationFailure(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    let failure = try strictFailure(body)
    return try await sendOperationReceipt(
      body: body,
      operationID: failure.operationId,
      routeSuffix: "failures",
      bodyLimit: Self.operationMessageBodyLimit,
      credential: credential
    )
  }

  /// Containment validates the complete record and its target. Transport binds the
  /// receipt to those unchanged bytes and keeps readiness a distinct message.
  package func submitScriptResult(
    _ body: Data, origin: String, runID: String, bodyLimit: Int, credential: DeviceSessionCredential
  ) async throws {
    guard body.count <= bodyLimit, ScriptReadinessWire.isCanonicalID(runID),
          let record = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
          record["scriptReadiness"] == nil, record["runId"] as? String == runID
    else { throw AgentHTTPTransportError.invalidRequest }
    let response = try await sendScriptReadiness(
      body: body, bodyLimit: bodyLimit, origin: origin, credential: credential,
      acceptedStatuses: ScriptResultSubmissionError.refusalStatuses.union([200])
    )
    // A refusal of the record itself is final. Session, availability and
    // transport failures stay retryable and keep the record pending.
    if ScriptResultSubmissionError.refusalStatuses.contains(response.statusCode) {
      throw ScriptResultSubmissionError.rejected
    }
    try StrictCompletionJSON.validate(response.body)
    guard let reply = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
          Set(reply.keys) == ["status", "receipt"], let status = reply["status"] as? String,
          status == "committed" || status == "replayed",
          let receipt = reply["receipt"] as? [String: String], Set(receipt.keys) == ["runId", "acceptedAt"],
          receipt["runId"] == runID, let accepted = receipt["acceptedAt"]
    else { throw AgentHTTPTransportError.invalidResponse }
    let date = ISO8601DateFormatter()
    if accepted.contains(".") { date.formatOptions.insert(.withFractionalSeconds) }
    guard date.date(from: accepted) != nil else { throw AgentHTTPTransportError.invalidResponse }
  }

  func sendScriptReadiness(
    body: Data, bodyLimit: Int, origin: String, credential: DeviceSessionCredential,
    acceptedStatuses: Set<Int> = [200]
  ) async throws -> AgentHTTPResponse {
    guard baseOrigin.absoluteString == origin else {
      throw AgentHTTPTransportError.invalidOrigin
    }
    return try await send(
      body: body,
      bodyLimit: bodyLimit,
      responseBodyLimit: bodyLimit,
      path: Self.scriptReadinessPath,
      idempotencyKey: nil,
      credential: credential,
      scriptReadiness: true,
      scriptReadinessStatuses: acceptedStatuses
    )
  }

  static func makeConfiguration(
    protocolClasses: [AnyClass]? = nil,
    requestTimeoutInterval: TimeInterval = 30,
    resourceTimeoutInterval: TimeInterval = Self.defaultResourceTimeoutInterval
  ) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForRequest = requestTimeoutInterval
    configuration.timeoutIntervalForResource = resourceTimeoutInterval
    configuration.protocolClasses = protocolClasses
    return configuration
  }

  func send(
    method: String = "POST",
    body: Data?,
    bodyLimit: Int?,
    responseBodyLimit: Int = Self.responseBodyLimit,
    path: String,
    queryItems: [URLQueryItem] = [],
    sendsJSON: Bool = true,
    contentEncoding: String? = nil,
    idempotencyKey: String?,
    credential: DeviceSessionCredential?,
    timeoutInterval: TimeInterval = 30,
    resourceTimeoutInterval: TimeInterval = Self.defaultResourceTimeoutInterval,
    policyDeliveryID: PolicyDeliveryID? = nil,
    scriptReadiness: Bool = false,
    scriptReadinessStatuses: Set<Int> = [200]
  ) async throws -> AgentHTTPResponse {
    guard body.map({ data in bodyLimit.map { data.count <= $0 } ?? false }) ?? true else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    guard !Task.isCancelled else {
      throw AgentHTTPTransportError.cancelled
    }

    let requestURL = endpoint(path: path, queryItems: queryItems)
    var request = URLRequest(url: requestURL)
    request.httpMethod = method
    // Every caller refuses a Content-Encoding reply, so ask for an identity one on all requests.
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    // Advertise the fixed set in DefinitionFileLocations on every page and receipt.
    // The server can still return the original Audacity scope.
    if path == Self.definitionFileScopePath || path == Self.definitionFileReceiptPath {
      request.setValue("shared-labels-v1", forHTTPHeaderField: "BrewMDM-Definition-Reader")
    }
    if scriptReadiness {
      request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    }
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = timeoutInterval
    if sendsJSON {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    if let contentEncoding {
      request.setValue(contentEncoding, forHTTPHeaderField: "Content-Encoding")
    }
    if let body {
      request.httpBody = body
    }
    if let idempotencyKey {
      request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
    }
    try Self.applyPolicyDeliveryID(policyDeliveryID, to: &request, path: path, method: method)
    if let credential {
      let token = credential.withUnsafeBytes {
        Data($0).base64EncodedString()
          .replacingOccurrences(of: "+", with: "-")
          .replacingOccurrences(of: "/", with: "_")
          .replacingOccurrences(of: "=", with: "")
      }
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    let session = httpSessions.session(request: timeoutInterval, resource: resourceTimeoutInterval) {
      let configuration = Self.makeConfiguration(
        protocolClasses: protocolClasses,
        requestTimeoutInterval: timeoutInterval,
        resourceTimeoutInterval: resourceTimeoutInterval
      )
      configureSession(configuration)
      return URLSession(
        configuration: configuration,
        delegate: AgentHTTPRedirectDenyingDelegate(),
        delegateQueue: nil
      )
    }
    defer { withExtendedLifetime(httpSessions) {} }

    do {
      // Foundation handles cancellation while waiting for headers. Once it
      // hands us the stream, stop just this transfer on cancellation or refusal.
      let (bytes, response) = try await session.bytes(for: request)
      let transfer = bytes.task
      return try await withTaskCancellationHandler {
        var consumed = false
        defer { if !consumed { transfer.cancel() } }
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else {
          throw AgentHTTPTransportError.invalidResponse
        }
        if scriptReadiness {
          try ScriptReadinessWire.validateHeaders(
            response, expectedURL: requestURL, statuses: scriptReadinessStatuses
          )
        }
        if response.expectedContentLength > responseBodyLimit {
          throw AgentHTTPTransportError.responseTooLarge
        }
        let policyDelivery: PolicyDeliveryMetadata =
          path == Self.effectivePolicyPath && method == "GET" && response.statusCode == 200
          ? .readInitialHeaders(response) : .absent

        var responseBody = Data()
        if response.expectedContentLength > 0 {
          responseBody.reserveCapacity(Int(response.expectedContentLength))
        }
        for try await byte in bytes {
          guard responseBody.count < responseBodyLimit else {
            throw AgentHTTPTransportError.responseTooLarge
          }
          responseBody.append(byte)
        }
        try Task.checkCancellation()
        consumed = true
        return AgentHTTPResponse(
          statusCode: response.statusCode,
          retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
          body: responseBody,
          contentType: response.value(forHTTPHeaderField: "Content-Type"),
          contentEncoding: response.value(forHTTPHeaderField: "Content-Encoding"),
          cacheControl: response.value(forHTTPHeaderField: "Cache-Control"),
          policyDelivery: policyDelivery,
          outputCategories: response.value(forHTTPHeaderField: "BrewMDM-Output-Categories")
        )
      } onCancel: {
        transfer.cancel()
      }
    } catch let error as AgentHTTPTransportError {
      throw error
    } catch is CancellationError {
      throw AgentHTTPTransportError.cancelled
    } catch {
      if Task.isCancelled {
        throw AgentHTTPTransportError.cancelled
      }
      throw AgentHTTPTransportError.transportFailed
    }
  }

  private static func applyPolicyDeliveryID(
    _ id: PolicyDeliveryID?, to request: inout URLRequest, path: String, method: String
  ) throws {
    guard let id else { return }
    guard path == policyApplicationAcknowledgementsPath, method == "POST" else {
      throw AgentHTTPTransportError.invalidRequest
    }
    request.setValue(id.wireValue, forHTTPHeaderField: PolicyDeliveryMetadata.header)
  }

  private func endpoint(path: String, queryItems: [URLQueryItem] = []) -> URL {
    var components = URLComponents(
      url: baseOrigin,
      resolvingAgainstBaseURL: false
    )!
    components.percentEncodedPath = path
    components.queryItems = queryItems.isEmpty ? nil : queryItems
    return components.url!
  }

  private func webSocketEndpoint(path: String) -> URL {
    var components = URLComponents(
      url: baseOrigin,
      resolvingAgainstBaseURL: false
    )!
    components.scheme = "wss"
    components.percentEncodedPath = path
    return components.url!
  }

  private static func makeWebSocketConnection(
    request: URLRequest,
    configuration: URLSessionConfiguration,
    maximumMessageSize: Int
  ) -> any AgentWebSocketConnection {
    FoundationAgentWebSocketConnection(
      request: request,
      configuration: configuration,
      maximumMessageSize: maximumMessageSize
    )
  }

  private static func webSocketCloseCode(
    for error: AgentHTTPTransportError
  ) -> URLSessionWebSocketTask.CloseCode {
    switch error {
    case .responseTooLarge:
      .messageTooBig
    case .invalidResponse:
      .unsupportedData
    case .cancelled:
      .goingAway
    default:
      .protocolError
    }
  }

  private func sendOperationReceipt(
    body: Data,
    operationID: String,
    routeSuffix: String,
    bodyLimit: Int,
    credential: DeviceSessionCredential
  ) async throws -> Data {
    let response = try await send(
      body: body,
      bodyLimit: bodyLimit,
      responseBodyLimit: bodyLimit,
      path: "/agent/v1/operations/\(operationID)/\(routeSuffix)",
      idempotencyKey: nil,
      credential: credential,
      timeoutInterval: Self.operationMessageTimeout,
      resourceTimeoutInterval: Self.operationMessageTimeout
    )
    if response.statusCode == 401 {
      throw AgentOperationAuthenticationError.unauthorized
    }
    if response.statusCode == 400 || response.statusCode == 409 {
      throw AgentOperationReportRefusedError.refused
    }
    guard response.statusCode == 200 else {
      throw AgentHTTPTransportError.invalidResponse
    }
    return response.body
  }

  private func strictAcknowledgementRequest(
    _ body: Data
  ) throws -> OperationAcknowledgementRequestV1 {
    try strictOperationBody(
      body, limit: Self.operationMessageBodyLimit, decodeOperationAcknowledgementRequestV1)
  }

  private func strictStartRequest(_ body: Data) throws -> OperationStartRequestV1 {
    try strictOperationBody(
      body, limit: Self.operationMessageBodyLimit, decodeOperationStartRequestV1)
  }

  private func strictOutputChunk(_ body: Data) throws -> OperationOutputChunkV1 {
    try strictOperationBody(
      body, limit: Self.operationOutputBodyLimit, decodeOperationOutputChunkV1)
  }

  private func strictResult(_ body: Data) throws -> String {
    guard body.count <= Self.operationMessageBodyLimit else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    do {
      switch try decodeOperationMessageV1(body) {
      case .result(let result):
        return result.operationId
      case .commandResult(let result):
        return result.operationId
      default:
        throw AgentHTTPTransportError.invalidRequest
      }
    } catch let error as AgentHTTPTransportError {
      throw error
    } catch {
      throw AgentHTTPTransportError.invalidRequest
    }
  }

  private func strictCommandResult(_ body: Data) throws -> CommandResultV1 {
    try strictOperationBody(body, limit: Self.operationMessageBodyLimit, decodeCommandResultV1)
  }

  private func strictFailure(_ body: Data) throws -> OperationFailureRequestV1 {
    try strictOperationBody(
      body, limit: Self.operationMessageBodyLimit, decodeOperationFailureRequestV1)
  }

  private func strictOperationBody<T>(
    _ body: Data,
    limit: Int,
    _ decode: (Data) throws -> T
  ) throws -> T {
    guard body.count <= limit else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    do {
      return try decode(body)
    } catch {
      throw AgentHTTPTransportError.invalidRequest
    }
  }

  private static func isExactHTTPSOrigin(_ url: URL) -> Bool {
    guard url.baseURL == nil,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.scheme?.lowercased() == "https",
      let host = components.host,
      !host.isEmpty,
      components.user == nil,
      components.password == nil,
      components.percentEncodedPath.isEmpty,
      components.query == nil,
      components.fragment == nil
    else {
      return false
    }
    return true
  }

  private static func isCanonicalIdempotencyKey(_ value: String) -> Bool {
    let bytes = value.utf8
    return (16...128).contains(bytes.count)
      && bytes.allSatisfy { (0x21...0x7e).contains($0) }
  }

  private static func isCanonicalNonNilUUID(_ value: String) -> Bool {
    guard value != "00000000-0000-0000-0000-000000000000",
          let parsed = UUID(uuidString: value)
    else {
      return false
    }
    return parsed.uuidString.lowercased() == value
  }
}

/// Copies of one transport share an origin and a fixed set of timeout profiles.
/// Each session owns its delegate, which has no reference back to this owner.
final class AgentHTTPSessions: Sendable {
  private struct Profile: Hashable {
    let request: TimeInterval
    let resource: TimeInterval
  }

  private let sessions = Mutex<[Profile: URLSession]>([:])

  func session(request: TimeInterval, resource: TimeInterval, create: () -> URLSession) -> URLSession {
    let profile = Profile(request: request, resource: resource)
    return sessions.withLock { sessions in
      if let session = sessions[profile] { return session }
      let session = create()
      sessions[profile] = session
      return session
    }
  }

  deinit {
    for session in sessions.withLock({ Array($0.values) }) {
      session.finishTasksAndInvalidate()
    }
  }
}

final class AgentHTTPRedirectDenyingDelegate: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

final class AgentWebSocketHandshakeDelegate: NSObject, URLSessionWebSocketDelegate {
  private let opened = Mutex(false)
  private let unauthorizedResponse = Mutex(false)

  static func authenticationDisposition(
    for method: String
  ) -> URLSession.AuthChallengeDisposition {
    method == NSURLAuthenticationMethodServerTrust
      ? .performDefaultHandling
      : .cancelAuthenticationChallenge
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (
        URLSession.AuthChallengeDisposition, URLCredential?
      ) -> Void
  ) {
    let disposition = Self.authenticationDisposition(
      for: challenge.protectionSpace.authenticationMethod
    )
    if disposition == .cancelAuthenticationChallenge,
      (challenge.failureResponse as? HTTPURLResponse)?.statusCode == 401
    {
      unauthorizedResponse.withLock { $0 = true }
    }
    completionHandler(
      disposition,
      nil
    )
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didOpenWithProtocol protocol: String?
  ) {
    opened.withLock { $0 = true }
  }

  func wasOpened() -> Bool {
    opened.withLock { $0 }
  }

  func receiveFailureDisposition(
    httpStatusCode: Int?,
    closeCode: URLSessionWebSocketTask.CloseCode,
    error: Error
  ) -> AgentWebSocketReceiveFailureDisposition {
    if unauthorizedResponse.withLock({ $0 }) || httpStatusCode == 401 {
      return .unauthorized
    }
    if wasOpened() {
      switch closeCode {
      case .goingAway:
        return .transportFailed
      case .invalid:
        return Self.isConnectionAvailabilityFailure(error)
          ? .transportFailed
          : .invalidResponse
      default:
        return .invalidResponse
      }
    }
    if httpStatusCode != nil {
      return .invalidResponse
    }
    return Self.isConnectionAvailabilityFailure(error)
      ? .transportFailed
      : .invalidResponse
  }

  private static func isConnectionAvailabilityFailure(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSURLErrorDomain {
      return [
        URLError.timedOut,
        .cannotFindHost,
        .cannotConnectToHost,
        .networkConnectionLost,
        .dnsLookupFailed,
        .resourceUnavailable,
        .notConnectedToInternet,
      ].contains(URLError.Code(rawValue: error.code))
    }
    if error.domain == NSPOSIXErrorDomain {
      return [
        ECONNABORTED,
        ECONNREFUSED,
        ECONNRESET,
        EHOSTDOWN,
        EHOSTUNREACH,
        ENETDOWN,
        ENETRESET,
        ENETUNREACH,
        ENOTCONN,
        ETIMEDOUT,
      ].contains(Int32(error.code))
    }
    return false
  }
}

extension AgentWebSocketConnection {
  var outputCategories: String? { nil }
}

final class FoundationAgentWebSocketConnection: AgentWebSocketConnection,
  @unchecked Sendable
{
  private let session: URLSession
  private let task: URLSessionWebSocketTask
  private let delegate: AgentWebSocketHandshakeDelegate
  private let receiveMessage: @Sendable () async throws -> URLSessionWebSocketTask.Message
  private let closed = Mutex(false)

  init(
    request: URLRequest,
    configuration: URLSessionConfiguration,
    maximumMessageSize: Int
  ) {
    let delegate = AgentWebSocketHandshakeDelegate()
    let session = URLSession(
      configuration: configuration,
      delegate: delegate,
      delegateQueue: nil
    )
    let task = session.webSocketTask(with: request)
    task.maximumMessageSize = maximumMessageSize
    self.session = session
    self.task = task
    self.delegate = delegate
    self.receiveMessage = { try await task.receive() }
    task.resume()
  }

  init(
    session: URLSession,
    task: URLSessionWebSocketTask,
    delegate: AgentWebSocketHandshakeDelegate,
    receiveMessage: @escaping @Sendable () async throws -> URLSessionWebSocketTask.Message
  ) {
    self.session = session
    self.task = task
    self.delegate = delegate
    self.receiveMessage = receiveMessage
  }

  var outputCategories: String? {
    (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "BrewMDM-Output-Categories")
  }

  func receive() async throws -> URLSessionWebSocketTask.Message {
    do {
      return try await receiveMessage()
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      switch delegate.receiveFailureDisposition(
        httpStatusCode: (task.response as? HTTPURLResponse)?.statusCode,
        closeCode: task.closeCode,
        error: error
      ) {
      case .unauthorized:
        throw AgentWebSocketConnectionError.unauthorized
      case .invalidResponse:
        throw AgentWebSocketConnectionError.invalidResponse
      case .transportFailed:
        throw error
      }
    }
  }

  func close(
    with code: URLSessionWebSocketTask.CloseCode,
    cancelPendingTasks: Bool
  ) {
    let shouldClose = closed.withLock { closed in
      guard !closed else {
        return false
      }
      closed = true
      return true
    }
    guard shouldClose else {
      return
    }

    task.cancel(with: code, reason: nil)
    if cancelPendingTasks {
      session.invalidateAndCancel()
    } else {
      session.finishTasksAndInvalidate()
    }
  }
}
