import BrewMDMProtocol
import Foundation

package enum EndpointUpdateHTTPMethod: Equatable, Sendable {
  case get
  case post
}

package struct EndpointUpdateHTTPRequest: Equatable, Sendable {
  package let method: EndpointUpdateHTTPMethod
  package let path: String
  package let contentType: String?
  package let body: Data?
}

package struct EndpointUpdateHTTPResponse: Equatable, Sendable {
  package let statusCode: Int
  package let contentType: String?
  package let contentEncoding: String?
  package let cacheControl: String?
  package let body: Data

  package init(
    statusCode: Int,
    contentType: String?,
    contentEncoding: String?,
    cacheControl: String?,
    body: Data
  ) {
    self.statusCode = statusCode
    self.contentType = contentType
    self.contentEncoding = contentEncoding
    self.cacheControl = cacheControl
    self.body = body
  }
}

package protocol EndpointUpdateHTTPTransport: Sendable {
  func send(_ request: EndpointUpdateHTTPRequest) async throws -> EndpointUpdateHTTPResponse
}

package enum EndpointUpdateDeliveryError: Error, Equatable, Sendable {
  case invalidRequest
  case transportFailed
  case cancelled
  case unexpectedStatus(Int)
  case unexpectedHeaders
  case resolveContentTypeMismatch
  case resolveContentEncodingPresent
  case resolveCacheControlMismatch
  case strictDecodeFailed
}

package enum EndpointUpdateAuthenticationError: Error, Equatable, Sendable {
  case unauthorized
}

package struct EndpointUpdateDeliveryClient: Sendable {
  private let transport: any EndpointUpdateHTTPTransport

  package init(transport: any EndpointUpdateHTTPTransport) {
    self.transport = transport
  }

  package func resolve() async throws -> EndpointUpdateResolveResponseV1 {
    let response = try await send(
      EndpointUpdateHTTPRequest(
        method: .get,
        path: "/agent/v1/endpoint-update/resolve",
        contentType: nil,
        body: nil
      ))
    guard response.statusCode == 200 else {
      throw EndpointUpdateDeliveryError.unexpectedStatus(response.statusCode)
    }
    guard response.contentType == "application/json" else {
      throw EndpointUpdateDeliveryError.resolveContentTypeMismatch
    }
    guard response.contentEncoding == nil else {
      throw EndpointUpdateDeliveryError.resolveContentEncodingPresent
    }
    guard response.cacheControl == "no-store" else {
      throw EndpointUpdateDeliveryError.resolveCacheControlMismatch
    }
    do {
      return try EndpointUpdateProtocolV1.decodeResolveResponse(response.body)
    } catch {
      throw EndpointUpdateDeliveryError.strictDecodeFailed
    }
  }

  package func reportStaged(manifestID: String) async throws {
    let body: Data
    do {
      body = try JSONSerialization.data(
        withJSONObject: ["manifestId": manifestID],
        options: [.sortedKeys]
      )
      _ = try EndpointUpdateProtocolV1.decodeStageRequest(body)
    } catch {
      throw EndpointUpdateDeliveryError.invalidRequest
    }
    let response = try await send(
      EndpointUpdateHTTPRequest(
        method: .post,
        path: "/agent/v1/endpoint-update/stages",
        contentType: "application/json",
        body: body
      ))
    try validateReceipt(response)
  }

  package func reportRefusal(
    manifestID: String,
    stage: EndpointUpdateFailureStageV1,
    cause: EndpointUpdateFailureCauseV1
  ) async throws {
    let body: Data
    do {
      body = try JSONSerialization.data(
        withJSONObject: [
          "manifestId": manifestID,
          "stage": stage.rawValue,
          "cause": cause.rawValue,
        ],
        options: [.sortedKeys]
      )
      _ = try EndpointUpdateProtocolV1.decodeRefusalRequest(body)
    } catch {
      throw EndpointUpdateDeliveryError.invalidRequest
    }
    let response = try await send(
      EndpointUpdateHTTPRequest(
        method: .post,
        path: "/agent/v1/endpoint-update/refusals",
        contentType: "application/json",
        body: body
      ))
    try validateReceipt(response)
  }

  package func reportTerminalOutcome(
    manifestID: String,
    outcome: EndpointUpdateTerminalOutcomeV1,
    failure: EndpointUpdateFailureV1?
  ) async throws {
    let body: Data
    do {
      // `failure` is required and explicitly null on `applied`, never omitted:
      // the schema requires the key. Round-tripping through the decoder before
      // sending catches a mis-paired outcome here rather than as a 400.
      var object: [String: Any] = [
        "manifestId": manifestID,
        "outcome": outcome.rawValue,
        "failure": NSNull(),
      ]
      if let failure {
        object["failure"] = ["stage": failure.stage.rawValue, "cause": failure.cause.rawValue]
      }
      body = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
      _ = try EndpointUpdateProtocolV1.decodeTerminalOutcomeRequest(body)
    } catch {
      throw EndpointUpdateDeliveryError.invalidRequest
    }
    let response = try await send(
      EndpointUpdateHTTPRequest(
        method: .post,
        path: "/agent/v1/endpoint-update/outcomes",
        contentType: "application/json",
        body: body
      ))
    try validateReceipt(response)
  }

  private func send(_ request: EndpointUpdateHTTPRequest) async throws
    -> EndpointUpdateHTTPResponse
  {
    do {
      return try await transport.send(request)
    } catch is CancellationError {
      throw EndpointUpdateDeliveryError.cancelled
    } catch let error as EndpointUpdateAuthenticationError {
      throw error
    } catch {
      throw EndpointUpdateDeliveryError.transportFailed
    }
  }

  private func validateReceipt(_ response: EndpointUpdateHTTPResponse) throws {
    guard response.statusCode == 204 else {
      throw EndpointUpdateDeliveryError.unexpectedStatus(response.statusCode)
    }
    guard response.contentType == nil,
      response.contentEncoding == nil,
      response.cacheControl == "no-store"
    else {
      throw EndpointUpdateDeliveryError.unexpectedHeaders
    }
    guard response.body.isEmpty else {
      throw EndpointUpdateDeliveryError.strictDecodeFailed
    }
  }
}
