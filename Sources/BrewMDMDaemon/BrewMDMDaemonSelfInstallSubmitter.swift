import BrewMDMDeviceIdentity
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

  package init(custodian: BrewMDMEnrollmentCustodian) {
    requestContext = {
      let origin = try await custodian.reportingOrigin()
      let credential = try await custodian.acquireSession()
      return (try URLSessionAgentHTTPTransport(baseOrigin: origin), credential)
    }
  }

  init(
    requestContext:
      @escaping @Sendable () async throws
      -> (any AgentHTTPTransport, DeviceSessionCredential)
  ) {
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
        return Self.acceptedResult(response.body)
      case 403:
        return .denied
      case 409:
        return .conflict
      case 429:
        return .rateLimited
      default:
        return .unavailable
      }
    } catch {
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
        return .unavailable(.invalidResponse)
      }
      guard response.statusCode == 200 else {
        return .unavailable(statusReason)
      }
      guard (try? BrewMDMDaemonCataloguePayloadDecoder.snapshot(response.body)) != nil else {
        return .unavailable(.invalidResponse)
      }
      return .available(response.body)
    } catch {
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
      guard response.statusCode == 201,
        (try? BrewMDMDaemonCataloguePayloadDecoder.request(response.body)) != nil
      else {
        return response.statusCode == 403 ? .denied : .unavailable(.transportFailure)
      }
      return .available(response.body)
    } catch {
      return .unavailable(.transportFailure)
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
