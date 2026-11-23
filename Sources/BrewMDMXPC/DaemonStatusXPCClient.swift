import BrewMDMProtocol
import Foundation

public final class BrewMDMDaemonStatusClient: BrewMDMDaemonStatusRequesting,
  BrewMDMDaemonDiagnosticsLogRequesting,
  BrewMDMDaemonSelfInstallRequesting,
  BrewMDMDaemonCatalogueRequesting,
  @unchecked Sendable
{
  private let machServiceName: BrewMDMDaemonStatusMachServiceName
  private let daemonIdentity: BrewMDMCodeSigningIdentity

  public init(
    machServiceName: BrewMDMDaemonStatusMachServiceName,
    daemonIdentity: BrewMDMCodeSigningIdentity
  ) {
    self.machServiceName = machServiceName
    self.daemonIdentity = daemonIdentity
  }

  public func status() async throws -> BrewMDMDaemonStatusSnapshot {
    let requestIdentifier = UUID()
    let request = BrewMDMDaemonStatusXPCRequest(requestIdentifier: requestIdentifier)
    let connection = NSXPCConnection(machServiceName: machServiceName.rawValue)
    connection.remoteObjectInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
    connection.setCodeSigningRequirement(daemonIdentity.designatedRequirement)

    return try await withCheckedThrowingContinuation { continuation in
      let resolver = BrewMDMDaemonStatusContinuationResolver(
        continuation,
        connection: connection
      )
      connection.interruptionHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.invalidationHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.activate()
      guard
        let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
          resolver.resume(.failure(.connectionUnavailable))
        }) as? BrewMDMDaemonStatusXPCProtocol
      else {
        resolver.resume(.failure(.connectionUnavailable))
        return
      }
      proxy.status(request) { reply in
        do {
          resolver.resume(
            .success(
              try BrewMDMDaemonStatusReplyValidator.validate(
                reply.reply,
                for: requestIdentifier
              )
            ))
        } catch let error as BrewMDMDaemonStatusClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  public func diagnosticsLog() async throws -> BrewMDMDaemonDiagnosticsLogExcerpt {
    let requestIdentifier = UUID()
    let request = BrewMDMDaemonStatusXPCRequest(
      requestIdentifier: requestIdentifier,
      includeDiagnosticsLog: true
    )
    let connection = catalogueConnection()
    return try await withCheckedThrowingContinuation { continuation in
      let resolver = BrewMDMDaemonStatusContinuationResolver(
        continuation,
        connection: connection
      )
      connection.interruptionHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.invalidationHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.activate()
      guard
        let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
          resolver.resume(.failure(.connectionUnavailable))
        }) as? BrewMDMDaemonStatusXPCProtocol
      else {
        resolver.resume(.failure(.connectionUnavailable))
        return
      }
      proxy.status(request) { reply in
        do {
          resolver.resume(
            .success(
              try BrewMDMDaemonDiagnosticsLogReplyValidator.validate(
                reply.reply,
                for: requestIdentifier
              )
            ))
        } catch let error as BrewMDMDaemonStatusClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  public func selfInstall(
    packageKind: HomebrewPackageKindV1,
    packageIdentity: String
  ) async throws -> UUID {
    guard BrewMDMDaemonSelfInstallXPCRequest.validIdentity(packageIdentity) else {
      throw BrewMDMDaemonSelfInstallClientError.invalidReply
    }
    let requestIdentifier = UUID()
    let request = BrewMDMDaemonSelfInstallXPCRequest(
      requestIdentifier: requestIdentifier,
      packageKind: packageKind,
      packageIdentity: packageIdentity
    )
    let connection = NSXPCConnection(machServiceName: machServiceName.rawValue)
    connection.remoteObjectInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
    connection.setCodeSigningRequirement(daemonIdentity.designatedRequirement)

    return try await withCheckedThrowingContinuation { continuation in
      let resolver = BrewMDMDaemonSelfInstallContinuationResolver(
        continuation,
        connection: connection
      )
      connection.interruptionHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.invalidationHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.activate()
      guard
        let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
          resolver.resume(.failure(.connectionUnavailable))
        }) as? BrewMDMDaemonStatusXPCProtocol
      else {
        resolver.resume(.failure(.connectionUnavailable))
        return
      }
      proxy.selfInstall(request) { reply in
        do {
          resolver.resume(
            .success(
              try BrewMDMDaemonSelfInstallReplyValidator.validate(
                reply,
                for: requestIdentifier
              )
            ))
        } catch let error as BrewMDMDaemonSelfInstallClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  public func catalogue() async throws -> BrewMDMDaemonCatalogueSnapshot {
    let requestIdentifier = UUID()
    let request = BrewMDMDaemonCatalogueXPCRequest(requestIdentifier: requestIdentifier)
    let connection = catalogueConnection()
    return try await withCheckedThrowingContinuation { continuation in
      let resolver = BrewMDMDaemonCatalogueContinuationResolver(
        continuation,
        connection: connection
      )
      connection.interruptionHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.invalidationHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.activate()
      guard
        let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
          resolver.resume(.failure(.connectionUnavailable))
        }) as? BrewMDMDaemonStatusXPCProtocol
      else {
        resolver.resume(.failure(.connectionUnavailable))
        return
      }
      proxy.catalogue(request) { reply in
        do {
          resolver.resume(
            .success(
              try BrewMDMDaemonCatalogueReplyValidator.snapshot(
                reply,
                for: requestIdentifier
              )
            ))
        } catch let error as BrewMDMDaemonCatalogueClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  public func requestCatalogueItem(
    packageKind: CataloguePackageKindV1,
    packageIdentity: String,
    justification: String
  ) async throws -> CatalogueRequestV1 {
    guard
      BrewMDMDaemonCatalogueRequestXPCRequest.valid(
        packageIdentity: packageIdentity,
        justification: justification
      )
    else {
      throw BrewMDMDaemonCatalogueClientError.invalidReply
    }
    let requestIdentifier = UUID()
    let request = BrewMDMDaemonCatalogueRequestXPCRequest(
      requestIdentifier: requestIdentifier,
      packageKind: packageKind,
      packageIdentity: packageIdentity,
      justification: justification
    )
    let connection = catalogueConnection()
    return try await withCheckedThrowingContinuation { continuation in
      let resolver = BrewMDMDaemonCatalogueContinuationResolver(
        continuation,
        connection: connection
      )
      connection.interruptionHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.invalidationHandler = {
        resolver.resume(.failure(.connectionUnavailable))
      }
      connection.activate()
      guard
        let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
          resolver.resume(.failure(.connectionUnavailable))
        }) as? BrewMDMDaemonStatusXPCProtocol
      else {
        resolver.resume(.failure(.connectionUnavailable))
        return
      }
      proxy.catalogueRequest(request) { reply in
        do {
          resolver.resume(
            .success(
              try BrewMDMDaemonCatalogueReplyValidator.request(
                reply,
                for: requestIdentifier
              )
            ))
        } catch let error as BrewMDMDaemonCatalogueClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  private func catalogueConnection() -> NSXPCConnection {
    let connection = NSXPCConnection(machServiceName: machServiceName.rawValue)
    connection.remoteObjectInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
    connection.setCodeSigningRequirement(daemonIdentity.designatedRequirement)
    return connection
  }
}

private final class BrewMDMDaemonStatusResolution: @unchecked Sendable {
  private let lock = NSLock()
  private var resolved = false

  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !resolved else { return false }
    resolved = true
    return true
  }
}

private final class BrewMDMDaemonStatusContinuationResolver<Value: Sendable>:
  @unchecked Sendable
{
  private let resolution = BrewMDMDaemonStatusResolution()
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Error>?
  private var connection: NSXPCConnection?

  init(_ continuation: CheckedContinuation<Value, Error>, connection: NSXPCConnection) {
    self.continuation = continuation
    self.connection = connection
  }

  func resume(_ result: Result<Value, BrewMDMDaemonStatusClientError>) {
    guard resolution.claim() else { return }
    lock.lock()
    let continuation = continuation
    let connection = connection
    self.continuation = nil
    self.connection = nil
    lock.unlock()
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

private final class BrewMDMDaemonSelfInstallContinuationResolver<Value: Sendable>:
  @unchecked Sendable
{
  private let resolution = BrewMDMDaemonStatusResolution()
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Error>?
  private var connection: NSXPCConnection?

  init(_ continuation: CheckedContinuation<Value, Error>, connection: NSXPCConnection) {
    self.continuation = continuation
    self.connection = connection
  }

  func resume(_ result: Result<Value, BrewMDMDaemonSelfInstallClientError>) {
    guard resolution.claim() else { return }
    lock.lock()
    let continuation = continuation
    let connection = connection
    self.continuation = nil
    self.connection = nil
    lock.unlock()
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

private final class BrewMDMDaemonCatalogueContinuationResolver<Value: Sendable>:
  @unchecked Sendable
{
  private let resolution = BrewMDMDaemonStatusResolution()
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Error>?
  private var connection: NSXPCConnection?

  init(_ continuation: CheckedContinuation<Value, Error>, connection: NSXPCConnection) {
    self.continuation = continuation
    self.connection = connection
  }

  func resume(_ result: Result<Value, BrewMDMDaemonCatalogueClientError>) {
    guard resolution.claim() else { return }
    lock.lock()
    let continuation = continuation
    let connection = connection
    self.continuation = nil
    self.connection = nil
    lock.unlock()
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
