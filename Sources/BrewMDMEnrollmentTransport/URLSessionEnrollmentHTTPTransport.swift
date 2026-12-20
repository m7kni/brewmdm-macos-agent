import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Synchronization

struct URLSessionEnrollmentHTTPTransport: EnrollmentHTTPTransport {
  private static let claimsPath = "/agent/v1/enrollment/claims"
  private static let selectionPath = "/agent/v1/enrollment/reader-selection"
  private static let challengesPath = "/agent/v1/enrollment/challenges"
  private static let completionPath = "/agent/v1/enrollment/complete"
  private static let preauthorisedPreparePath =
    "/agent/v1/enrollment/preauthorized/prepare"
  private static let preauthorisedReconcilePath =
    "/agent/v1/enrollment/preauthorized/reconcile"
  private static let bodyLimit = DeviceAuthenticationV2Limits.enrollmentIngressBytes

  private let baseOrigin: URL
  private let redirectDelegate: EnrollmentHTTPRedirectDenyingDelegate
  private let session: URLSession

  init(origin: EnrollmentOrigin) {
    self.init(validatedBaseOrigin: origin.url, protocolClasses: nil)
  }

  init(
    baseOrigin: URL,
    protocolClasses: [AnyClass]? = nil,
    configureSession: (URLSessionConfiguration) -> Void = { _ in }
  ) throws {
    guard Self.isExactHTTPSOrigin(baseOrigin) else {
      throw EnrollmentHTTPTransportError.invalidOrigin
    }
    self.init(
      validatedBaseOrigin: baseOrigin, protocolClasses: protocolClasses,
      configureSession: configureSession
    )
  }

  private init(
    validatedBaseOrigin: URL,
    protocolClasses: [AnyClass]?,
    configureSession: (URLSessionConfiguration) -> Void = { _ in }
  ) {
    baseOrigin = validatedBaseOrigin
    let delegate = EnrollmentHTTPRedirectDenyingDelegate()
    redirectDelegate = delegate
    let configuration = Self.makeConfiguration(protocolClasses: protocolClasses)
    configureSession(configuration)
    session = URLSession(
      configuration: configuration,
      delegate: delegate,
      delegateQueue: nil
    )
  }

  func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
    try await send(body: body, path: Self.claimsPath, claimAuthority: nil, idempotencyKey: nil)
  }

  func preparePreauthorisedEnrollment(
    body: Data,
    reconcile: Bool
  ) async throws -> EnrollmentHTTPResponse {
    try await send(
      body: body,
      path: reconcile ? Self.preauthorisedReconcilePath : Self.preauthorisedPreparePath,
      claimAuthority: nil,
      idempotencyKey: nil
    )
  }

  func provePreapproval(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret
  ) async throws -> EnrollmentHTTPResponse {
    try await send(
      body: body,
      path: Self.completionPath,
      claimAuthority: ClaimAuthority(id: claimID, secret: claimSecret),
      idempotencyKey: nil
    )
  }

  func readerSelection(claimID: String, claimSecret: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
    try await send(
      body: Data("{}".utf8), path: Self.selectionPath,
      claimAuthority: ClaimAuthority(id: claimID, secret: claimSecret), idempotencyKey: nil
    )
  }

  func claimChallenge(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret
  ) async throws -> EnrollmentHTTPResponse {
    try await send(
      body: body,
      path: Self.challengesPath,
      claimAuthority: ClaimAuthority(id: claimID, secret: claimSecret),
      idempotencyKey: nil
    )
  }

  func completeEnrollment(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret,
    idempotencyKey: String
  ) async throws -> EnrollmentHTTPResponse {
    guard Self.isCanonicalIdempotencyKey(idempotencyKey) else {
      throw EnrollmentHTTPTransportError.invalidRequest
    }
    return try await send(
      body: body,
      path: Self.completionPath,
      claimAuthority: ClaimAuthority(id: claimID, secret: claimSecret),
      idempotencyKey: idempotencyKey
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
    path: String,
    claimAuthority: ClaimAuthority?,
    idempotencyKey: String?
  ) async throws -> EnrollmentHTTPResponse {
    guard body.count <= Self.bodyLimit else {
      throw EnrollmentHTTPTransportError.requestTooLarge
    }
    guard claimAuthority.map({ Self.isCanonicalUUID($0.id) }) ?? true else {
      throw EnrollmentHTTPTransportError.invalidRequest
    }
    guard !Task.isCancelled else {
      throw EnrollmentHTTPTransportError.cancelledPreDispatch
    }

    var request = URLRequest(url: endpoint(path: path))
    request.httpMethod = "POST"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 30
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    if path == Self.selectionPath {
      request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    }
    if let idempotencyKey {
      request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
    }

    let dispatch = EnrollmentHTTPDispatchState()

    return try await withTaskCancellationHandler {
      guard dispatch.begin() else {
        throw EnrollmentHTTPTransportError.cancelledPreDispatch
      }
      if let claimAuthority {
        request.setValue(claimAuthority.id, forHTTPHeaderField: "BrewMDM-Claim-Id")
        request.setValue(
          "BrewMDM-Claim \(claimAuthority.secret.withUnsafeBytes { Data($0).base64URLEncodedString })",
          forHTTPHeaderField: "Authorization"
        )
      }

      do {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else {
          throw EnrollmentHTTPTransportError.invalidResponse
        }
        if path == Self.selectionPath, response.statusCode == 200, response.mimeType?.lowercased() != "application/json" {
          throw EnrollmentHTTPTransportError.invalidResponse
        }
        if response.expectedContentLength > Self.bodyLimit {
          throw EnrollmentHTTPTransportError.responseTooLarge
        }

        var responseBody = Data()
        if response.expectedContentLength > 0 {
          responseBody.reserveCapacity(Int(response.expectedContentLength))
        }
        for try await byte in bytes {
          guard responseBody.count < Self.bodyLimit else {
            throw EnrollmentHTTPTransportError.responseTooLarge
          }
          responseBody.append(byte)
        }
        return EnrollmentHTTPResponse(
          statusCode: response.statusCode,
          retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
          body: responseBody
        )
      } catch let error as EnrollmentHTTPTransportError {
        throw error
      } catch is CancellationError {
        throw EnrollmentHTTPTransportError.cancelledPostDispatch
      } catch {
        if Task.isCancelled {
          throw EnrollmentHTTPTransportError.cancelledPostDispatch
        }
        throw EnrollmentHTTPTransportError.transportFailedPostDispatch
      }
    } onCancel: {
      dispatch.cancel()
    }
  }

  private func endpoint(path: String) -> URL {
    var components = URLComponents(url: baseOrigin, resolvingAgainstBaseURL: false)!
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

  private static func isCanonicalUUID(_ value: String) -> Bool {
    UUID(uuidString: value)?.uuidString.lowercased() == value
  }

  private static func isCanonicalIdempotencyKey(_ value: String) -> Bool {
    let bytes = value.utf8
    return (16...128).contains(bytes.count)
      && bytes.allSatisfy { (0x21...0x7e).contains($0) }
  }
}

final class EnrollmentHTTPRedirectDenyingDelegate: NSObject, URLSessionTaskDelegate {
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

private struct ClaimAuthority {
  let id: String
  let secret: DeviceClaimSecret
}

private final class EnrollmentHTTPDispatchState: Sendable {
  private let state = Mutex(false)

  func begin() -> Bool {
    state.withLock {
      guard !$0 else { return false }
      $0 = true
      return true
    }
  }

  func cancel() {
    state.withLock { $0 = true }
  }
}

private extension Data {
  var base64URLEncodedString: String {
    base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}
