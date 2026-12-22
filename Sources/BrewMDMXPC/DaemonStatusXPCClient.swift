import BrewMDMProtocol
import Foundation
import Synchronization

public final class BrewMDMDaemonStatusClient: BrewMDMDaemonStatusRequesting,
  BrewMDMDaemonDiagnosticsLogRequesting,
  BrewMDMDaemonPolicyStateRequesting,
  BrewMDMDaemonSelfInstallRequesting,
  BrewMDMDaemonCatalogueRequesting,
  BrewMDMSetupProgressRequesting,
  BrewMDMDaemonLocalHomebrewRequesting, BrewMDMDaemonLocalHomebrewReadRequesting,
  Sendable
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
    try await requestStatus().snapshot
  }

  public func diagnosticsLog() async throws -> BrewMDMDaemonDiagnosticsLogExcerpt {
    let diagnostics = try await diagnostics()
    guard let log = diagnostics.log else { throw BrewMDMDaemonStatusClientError.invalidReply }
    return log
  }

  public func diagnostics() async throws -> BrewMDMDaemonDiagnostics {
    let reply = try await requestStatus(includeDiagnosticsLog: true)
    return .init(
      log: reply.diagnosticsLog,
      appliedPolicyRevision: reply.appliedPolicyRevision
    )
  }

  public func policyState() async throws -> BrewMDMDaemonPolicyState? {
    try await requestStatus(includePolicyState: true).policyState
  }

  /// Read the standalone tools observation over the authenticated status service.
  public func commandLineTools() async throws -> BrewMDMCommandLineToolsStatus? {
    let identifier = UUID()
    return try await statusRequest { proxy, resolver in
      proxy.commandLineTools(identifier as NSUUID) { reply in
        do {
          resolver.resume(.success(try reply.observation(for: identifier)))
        } catch let error as BrewMDMDaemonStatusClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  /// Forward one validated local Homebrew request and wait for its closed outcome.
  /// A managed operation can take minutes; the connection stays open until the
  /// daemon replies or the connection fails.
  public func localHomebrew(
    _ request: BrewMDMLocalHomebrewRequest
  ) async throws -> BrewMDMLocalHomebrewOutcome {
    let requestIdentifier = UUID()
    let encoded = BrewMDMDaemonLocalHomebrewXPCRequest(
      requestIdentifier: requestIdentifier,
      request: request
    )
    return try await statusRequest { proxy, resolver in
      proxy.localHomebrew(encoded) { reply in
        do {
          resolver.resume(.success(
            try BrewMDMDaemonLocalHomebrewReplyValidator.outcome(reply, for: requestIdentifier)
          ))
        } catch let error as BrewMDMDaemonStatusClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  /// Ask the daemon to answer one validated read-only Homebrew command.
  public func localHomebrewRead(
    _ request: BrewMDMLocalHomebrewRead
  ) async throws -> BrewMDMLocalHomebrewReadResult {
    let requestIdentifier = UUID()
    let encoded = BrewMDMDaemonLocalHomebrewReadXPCRequest(requestIdentifier: requestIdentifier, request: request)
    return try await statusRequest { proxy, resolver in
      proxy.localHomebrewRead(encoded) { reply in
        guard reply.requestIdentifier == requestIdentifier else {
          resolver.resume(.failure(.replyMismatch))
          return
        }
        resolver.resume(.success(reply.result))
      }
    }
  }

  package func setupProgress() async throws -> BrewMDMSetupProgress? {
    try await requestStatus(includeSetupProgress: true).setupProgress
  }

  private func requestStatus(
    includeDiagnosticsLog: Bool = false,
    includeSetupProgress: Bool = false,
    includePolicyState: Bool = false
  ) async throws -> BrewMDMDaemonStatusReply {
    let requestIdentifier = UUID()
    let request = BrewMDMDaemonStatusXPCRequest(
      requestIdentifier: requestIdentifier,
      includeDiagnosticsLog: includeDiagnosticsLog,
      includeSetupProgress: includeSetupProgress,
      includePolicyState: includePolicyState
    )
    return try await statusRequest { proxy, resolver in
      proxy.status(request) { encodedReply in
        let reply = encodedReply.reply
        do {
          _ = try BrewMDMDaemonStatusReplyValidator.validate(reply, for: requestIdentifier)
          resolver.resume(.success(reply))
        } catch let error as BrewMDMDaemonStatusClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  private func statusRequest<Value: Sendable>(
    _ send: (BrewMDMDaemonStatusXPCProtocol, BrewMDMDaemonStatusContinuationResolver<Value>) -> Void
  ) async throws -> Value {
    let connection = statusConnection()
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
      send(proxy, resolver)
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
    let connection = statusConnection()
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
    let connection = statusConnection()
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

  private func managedCataloguePayload(
    identifier: UUID,
    send: (any BrewMDMDaemonStatusXPCProtocol, @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void) -> Void
  ) async throws -> Data {
    let connection = statusConnection()
    return try await withCheckedThrowingContinuation { continuation in
      let resolver = BrewMDMDaemonCatalogueContinuationResolver(continuation, connection: connection)
      connection.interruptionHandler = { resolver.resume(.failure(.connectionUnavailable)) }
      connection.invalidationHandler = { resolver.resume(.failure(.connectionUnavailable)) }
      connection.activate()
      guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
        resolver.resume(.failure(.connectionUnavailable))
      }) as? BrewMDMDaemonStatusXPCProtocol else {
        resolver.resume(.failure(.connectionUnavailable))
        return
      }
      send(proxy) { reply in
        do {
          resolver.resume(.success(try BrewMDMDaemonCatalogueReplyValidator.payload(reply, for: identifier)))
        } catch let error as BrewMDMDaemonCatalogueClientError {
          resolver.resume(.failure(error))
        } catch {
          resolver.resume(.failure(.invalidReply))
        }
      }
    }
  }

  package func companionNotices() async throws -> CompanionNoticesQueryResponseV1 {
    let payload: Data = try await statusRequest { proxy, resolver in
      proxy.companionNotices { data in
        resolver.resume(data.map { .success($0) } ?? .failure(.invalidReply))
      }
    }
    return try CompanionNoticesProtocolV1.decodeQueryResponse(payload)
  }

  package func reportCompanionNotice(_ id: String, event: CompanionNoticesReceiptEventV1) async throws {
    guard let identifier = UUID(uuidString: id), identifier.uuidString.lowercased() == id else {
      throw BrewMDMDaemonStatusClientError.invalidReply
    }
    let payload: Data = try await statusRequest { proxy, resolver in
      proxy.companionNoticeReceipt(identifier as NSUUID, acknowledged: event == .acknowledged) { data in
        resolver.resume(data.map { .success($0) } ?? .failure(.invalidReply))
      }
    }
    try BrewMDMCompanionNoticePayload.validateReceipt(payload, id: id, event: event)
  }

  private func statusConnection() -> NSXPCConnection {
    let connection = NSXPCConnection(machServiceName: machServiceName.rawValue)
    connection.remoteObjectInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
    connection.setCodeSigningRequirement(daemonIdentity.designatedRequirement)
    return connection
  }
}

extension BrewMDMDaemonStatusClient: BrewMDMCompanionNoticesRequesting {}

extension BrewMDMDaemonStatusClient: BrewMDMPendingNativeUpdatesRequesting {
  package func pendingNativeUpdates() async throws -> PendingNativeUpdatesResponseV1 {
    let payload: Data = try await statusRequest { proxy, resolver in
      proxy.pendingNativeUpdates { data in
        resolver.resume(data.map { .success($0) } ?? .failure(.invalidReply))
      }
    }
    return try PendingNativeUpdatesProtocolV1.decodeResponse(payload)
  }
}

extension BrewMDMDaemonStatusClient: BrewMDMManagedCatalogueRequesting {
  package func managedCatalogue(_ query: BrewMDMManagedCatalogueQuery) async throws -> ManagedCatalogueQueryResponseV2 {
    let identifier = UUID()
    let payload = try await managedCataloguePayload(identifier: identifier) { proxy, reply in
      proxy.managedCatalogue(BrewMDMManagedCatalogueQueryXPC(identifier: identifier, query: query), reply: reply)
    }
    return try BrewMDMManagedCataloguePayload.page(payload, for: query)
  }

  package func requestManagedPackage(
    _ selection: BrewMDMManagedCatalogueSelection, key: UUID
  ) async throws -> ManagedCatalogueRequestSummaryV1 {
    // The operation key survives a retry; the XPC exchange identifier never does.
    let identifier = UUID()
    let payload = try await managedCataloguePayload(identifier: identifier) { proxy, reply in
      proxy.managedCatalogueRequest(
        BrewMDMManagedCatalogueSelectionXPC(identifier: identifier, key: key, selection: selection), reply: reply)
    }
    return try BrewMDMManagedCataloguePayload.result(payload, for: selection)
  }
}

private final class BrewMDMDaemonStatusResolution: Sendable {
  private let resolved = Mutex(false)

  func claim() -> Bool {
    resolved.withLock {
      guard !$0 else { return false }
      $0 = true
      return true
    }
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
