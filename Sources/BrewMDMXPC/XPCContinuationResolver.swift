import Foundation

/// Resumes one XPC exchange exactly once, then tears its connection down.
final class XPCContinuationResolver<Value: Sendable, Failure: Error & Sendable>: @unchecked Sendable {
  private let resolution = BrewMDMRootHelperSingleResolution()
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Error>?
  private var connection: NSXPCConnection?

  init(_ continuation: CheckedContinuation<Value, Error>, connection: NSXPCConnection) {
    self.continuation = continuation
    self.connection = connection
  }

  func resume(_ result: Result<Value, Failure>) {
    guard resolution.claim() else { return }
    lock.lock()
    let continuation = continuation
    let connection = connection
    self.continuation = nil
    self.connection = nil
    lock.unlock()
    // Invalidate outside the lock: invalidation can call back into this resolver.
    connection?.interruptionHandler = nil
    connection?.invalidationHandler = nil
    connection?.invalidate()
    switch result {
    case .success(let value):
      continuation?.resume(returning: value)
    case .failure(let error):
      continuation?.resume(throwing: error)
    }
  }
}

/// Runs one request over a configured, not yet activated, connection. Every
/// connection failure resumes with `unavailable`; `send` resumes on reply.
func withXPCReply<Value: Sendable, Failure: Error & Sendable, Proxy>(
  _ connection: NSXPCConnection,
  as _: Proxy.Type,
  unavailable: Failure,
  send: (Proxy, XPCContinuationResolver<Value, Failure>) -> Void
) async throws -> Value {
  try await withCheckedThrowingContinuation { continuation in
    let resolver = XPCContinuationResolver<Value, Failure>(continuation, connection: connection)
    connection.interruptionHandler = {
      resolver.resume(.failure(unavailable))
    }
    connection.invalidationHandler = {
      resolver.resume(.failure(unavailable))
    }
    connection.activate()
    guard
      let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
        resolver.resume(.failure(unavailable))
      }) as? Proxy
    else {
      resolver.resume(.failure(unavailable))
      return
    }
    send(proxy, resolver)
  }
}
