import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation

package struct BrewMDMDaemonSelfInstallSubmitter: BrewMDMDaemonSelfInstallSubmitting,
  BrewMDMDaemonCatalogueSubmitting,
  Sendable
{
  private let requestContext:
    @Sendable () async throws
      -> (any AgentHTTPTransport, DeviceSessionCredential)
  private let logger: any BrewMDMEndpointLogging

  package init(
    custodian: BrewMDMEnrollmentCustodian,
    logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger()
  ) {
    self.logger = logger
    requestContext = {
      let origin = try await custodian.reportingOrigin()
      let credential = try await custodian.acquireSession()
      return (try URLSessionAgentHTTPTransport(baseOrigin: origin), credential)
    }
  }

  init(
    logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger(),
    requestContext:
      @escaping @Sendable () async throws
      -> (any AgentHTTPTransport, DeviceSessionCredential)
  ) {
    self.logger = logger
    self.requestContext = requestContext
  }

  public func submitSelfInstall(
    _ submission: BrewMDMDaemonSelfInstallSubmission
  ) async -> BrewMDMDaemonSelfInstallResult {
    do {
      let body = try Self.requestBody(submission)
      let (transport, credential) = try await requestContext()
      let response = try await transport.catalogueSelfInstall(
        body: body,
        idempotencyKey: submission.requestIdentifier.uuidString.lowercased(),
        credential: credential
      )
      switch response.statusCode {
      case 201:
        let result = Self.acceptedResult(response.body)
        switch result {
        case .accepted:
          logger.record(.init(component: .daemon, event: .selfInstallRequestSucceeded))
        default:
          logger.record(.init(
            component: .daemon,
            event: .selfInstallRequestFailed,
            cause: .invalidResponse
          ))
        }
        return result
      case 403:
        logger.record(.init(component: .daemon, event: .selfInstallRequestFailed, cause: .denied))
        return .denied
      case 409:
        logger.record(.init(component: .daemon, event: .selfInstallRequestFailed, cause: .conflict))
        return .conflict
      case 429:
        logger.record(.init(component: .daemon, event: .selfInstallRequestFailed, cause: .rateLimited))
        return .rateLimited
      default:
        logger.record(.init(
          component: .daemon,
          event: .selfInstallRequestFailed,
          cause: BrewMDMEndpointLogCause(httpStatusCode: response.statusCode) ?? .invalidResponse
        ))
        return .unavailable
      }
    } catch {
      logger.record(.init(
        component: .daemon,
        event: .selfInstallRequestFailed,
        cause: Self.logCause(for: error)
      ))
      return .unavailable
    }
  }

  public func catalogue(
    for localUser: BrewMDMLocalMacOSUser
  ) async -> BrewMDMDaemonCataloguePayloadResult {
    do {
      let body = try Self.catalogueBody(localUser)
      let (transport, credential) = try await requestContext()
      let response = try await transport.catalogue(body: body, credential: credential)
      guard
        let statusReason = BrewMDMDaemonCatalogueFailureReason(
          httpStatusCode: response.statusCode
        )
      else {
        logger.record(.init(component: .daemon, event: .catalogueQueryFailed, cause: .invalidResponse))
        return .unavailable(.invalidResponse)
      }
      guard response.statusCode == 200 else {
        logger.record(.init(
          component: .daemon,
          event: .catalogueQueryFailed,
          cause: BrewMDMEndpointLogCause(httpStatusCode: response.statusCode) ?? .invalidResponse
        ))
        return .unavailable(statusReason)
      }
      guard (try? BrewMDMDaemonCataloguePayloadDecoder.snapshot(response.body)) != nil else {
        logger.record(.init(component: .daemon, event: .catalogueQueryFailed, cause: .invalidResponse))
        return .unavailable(.invalidResponse)
      }
      logger.record(.init(component: .daemon, event: .catalogueQuerySucceeded))
      return .available(response.body)
    } catch {
      logger.record(.init(
        component: .daemon,
        event: .catalogueQueryFailed,
        cause: Self.logCause(for: error)
      ))
      return .unavailable(.transportFailure)
    }
  }

  public func submitCatalogueRequest(
    _ submission: BrewMDMDaemonCatalogueRequestSubmission
  ) async -> BrewMDMDaemonCataloguePayloadResult {
    do {
      let body = try Self.catalogueRequestBody(submission)
      let (transport, credential) = try await requestContext()
      let response = try await transport.catalogueRequest(
        body: body,
        idempotencyKey: submission.requestIdentifier.uuidString.lowercased(),
        credential: credential
      )
      if response.statusCode == 403 {
        logger.record(.init(
          component: .daemon,
          event: .catalogueRequestFailed,
          cause: .denied
        ))
        return .denied
      }
      guard let statusReason = BrewMDMDaemonCatalogueFailureReason(
        httpStatusCode: response.statusCode
      ) else {
        logger.record(.init(
          component: .daemon,
          event: .catalogueRequestFailed,
          cause: .invalidResponse
        ))
        return .unavailable(.invalidResponse)
      }
      guard response.statusCode == 201 else {
        logger.record(.init(
          component: .daemon,
          event: .catalogueRequestFailed,
          cause: BrewMDMEndpointLogCause(httpStatusCode: response.statusCode) ?? .invalidResponse
        ))
        return .unavailable(statusReason)
      }
      guard (try? BrewMDMDaemonCataloguePayloadDecoder.request(response.body)) != nil else {
        logger.record(.init(
          component: .daemon,
          event: .catalogueRequestFailed,
          cause: .invalidResponse
        ))
        return .unavailable(.invalidResponse)
      }
      logger.record(.init(component: .daemon, event: .catalogueRequestSucceeded))
      return .available(response.body)
    } catch {
      logger.record(.init(
        component: .daemon,
        event: .catalogueRequestFailed,
        cause: Self.logCause(for: error)
      ))
      return .unavailable(.transportFailure)
    }
  }

  private static func logCause(for error: Error) -> BrewMDMEndpointLogCause {
    guard let error = error as? AgentHTTPTransportError else {
      return error is CancellationError || Task.isCancelled ? .cancelled : .transportFailure
    }
    switch error {
    case .invalidOrigin:
      return .invalidOrigin
    case .invalidRequest:
      return .invalidRequest
    case .requestTooLarge:
      return .requestTooLarge
    case .responseTooLarge:
      return .responseTooLarge
    case .invalidResponse:
      return .invalidResponse
    case .transportFailed:
      return .transportFailure
    case .cancelled:
      return .cancelled
    }
  }

  private static func requestBody(
    _ submission: BrewMDMDaemonSelfInstallSubmission
  ) throws -> Data {
    guard BrewMDMDaemonSelfInstallXPCRequest.validIdentity(submission.packageIdentity),
      valid(submission.localUser)
    else {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try JSONSerialization.data(
      withJSONObject: [
        "schemaVersion": 1,
        "package": [
          "kind": submission.packageKind.rawValue,
          "identity": submission.packageIdentity,
        ],
        "localUser": [
          "kind": "local-macos-user",
          "uid": submission.localUser.uid,
          "auditSessionId": submission.localUser.auditSessionID,
        ],
      ],
      options: [.sortedKeys]
    )
  }

  private static func catalogueBody(_ localUser: BrewMDMLocalMacOSUser) throws -> Data {
    guard valid(localUser) else { throw AgentHTTPTransportError.invalidRequest }
    return try JSONSerialization.data(
      withJSONObject: [
        "schemaVersion": 1,
        "localUser": localUserObject(localUser),
      ],
      options: [.sortedKeys]
    )
  }

  private static func catalogueRequestBody(
    _ submission: BrewMDMDaemonCatalogueRequestSubmission
  ) throws -> Data {
    guard valid(submission.localUser),
      BrewMDMDaemonCatalogueRequestXPCRequest.valid(
        packageIdentity: submission.packageIdentity,
        justification: submission.justification
      )
    else {
      throw AgentHTTPTransportError.invalidRequest
    }
    return try JSONSerialization.data(
      withJSONObject: [
        "schemaVersion": 1,
        "package": [
          "kind": submission.packageKind.rawValue,
          "identity": submission.packageIdentity,
        ],
        "justification": submission.justification,
        "localUser": localUserObject(submission.localUser),
      ],
      options: [.sortedKeys]
    )
  }

  private static func valid(_ localUser: BrewMDMLocalMacOSUser) -> Bool {
    localUser.uid >= UInt64(CatalogueLimitsV1.localUserUIDMinimum)
      && localUser.uid <= UInt64(CatalogueLimitsV1.localUserUIDMaximum)
      && localUser.auditSessionID
        >= Int64(CatalogueLimitsV1.localUserAuditSessionIDMinimum)
      && localUser.auditSessionID
        <= Int64(CatalogueLimitsV1.localUserAuditSessionIDMaximum)
  }

  private static func localUserObject(_ localUser: BrewMDMLocalMacOSUser) -> [String: Any] {
    [
      "kind": "local-macos-user",
      "uid": localUser.uid,
      "auditSessionId": localUser.auditSessionID,
    ]
  }

  private static func acceptedResult(_ body: Data) -> BrewMDMDaemonSelfInstallResult {
    guard let value = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      Set(value.keys) == ["schemaVersion", "status", "operationId"],
      (value["schemaVersion"] as? NSNumber)?.intValue == 1,
      value["status"] as? String == "accepted",
      let rawIdentifier = value["operationId"] as? String,
      let identifier = UUID(uuidString: rawIdentifier),
      identifier.uuidString.lowercased() == rawIdentifier
    else {
      return .unavailable
    }
    return .accepted(operationIdentifier: identifier)
  }
}
