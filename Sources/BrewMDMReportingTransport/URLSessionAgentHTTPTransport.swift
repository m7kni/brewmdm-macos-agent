import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

public struct URLSessionAgentHTTPTransport: AgentHTTPTransport {
  private static let challengePath = "/agent/v1/authentication/challenges"
  private static let sessionPath = "/agent/v1/authentication/session"
  private static let inventoryPath = "/agent/v1/inventory/homebrew/snapshots"
  private static let controlBodyLimit = DeviceAuthenticationV2Limits.authenticationIngressBytes
  private static let inventoryBodyLimit = HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes
  private static let responseBodyLimit = DeviceAuthenticationV2Limits.authenticationIngressBytes

  private let baseOrigin: URL
  private let protocolClasses: [AnyClass]?

  public init(baseOrigin: URL) throws {
    try self.init(baseOrigin: baseOrigin, protocolClasses: nil)
  }

  init(baseOrigin: URL, protocolClasses: [AnyClass]) throws {
    try self.init(baseOrigin: baseOrigin, protocolClasses: Optional(protocolClasses))
  }

  private init(baseOrigin: URL, protocolClasses: [AnyClass]?) throws {
    guard Self.isExactHTTPSOrigin(baseOrigin) else {
      throw AgentHTTPTransportError.invalidOrigin
    }
    self.baseOrigin = baseOrigin
    self.protocolClasses = protocolClasses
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

  static func makeConfiguration(
    protocolClasses: [AnyClass]? = nil
  ) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 60
    configuration.protocolClasses = protocolClasses
    return configuration
  }

  private func send(
    body: Data,
    bodyLimit: Int,
    path: String,
    idempotencyKey: String?,
    credential: DeviceSessionCredential?
  ) async throws -> AgentHTTPResponse {
    guard body.count <= bodyLimit else {
      throw AgentHTTPTransportError.requestTooLarge
    }
    guard !Task.isCancelled else {
      throw AgentHTTPTransportError.cancelled
    }

    var request = URLRequest(url: endpoint(path: path))
    request.httpMethod = "POST"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 30
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    if let idempotencyKey {
      request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
    }
    if let credential {
      let token = credential.withUnsafeBytes {
        Data($0).base64EncodedString()
          .replacingOccurrences(of: "+", with: "-")
          .replacingOccurrences(of: "/", with: "_")
          .replacingOccurrences(of: "=", with: "")
      }
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    let delegate = AgentHTTPRedirectDenyingDelegate()
    let session = URLSession(
      configuration: Self.makeConfiguration(protocolClasses: protocolClasses),
      delegate: delegate,
      delegateQueue: nil
    )
    defer { session.invalidateAndCancel() }

    do {
      return try await withTaskCancellationHandler {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else {
          throw AgentHTTPTransportError.invalidResponse
        }
        if response.expectedContentLength > Self.responseBodyLimit {
          throw AgentHTTPTransportError.responseTooLarge
        }

        var responseBody = Data()
        if response.expectedContentLength > 0 {
          responseBody.reserveCapacity(Int(response.expectedContentLength))
        }
        for try await byte in bytes {
          guard responseBody.count < Self.responseBodyLimit else {
            throw AgentHTTPTransportError.responseTooLarge
          }
          responseBody.append(byte)
        }
        return AgentHTTPResponse(
          statusCode: response.statusCode,
          retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
          body: responseBody
        )
      } onCancel: {
        session.invalidateAndCancel()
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

  private func endpoint(path: String) -> URL {
    var components = URLComponents(
      url: baseOrigin,
      resolvingAgainstBaseURL: false
    )!
    components.percentEncodedPath = path
    return components.url!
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
