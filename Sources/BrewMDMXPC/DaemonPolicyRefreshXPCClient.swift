import Foundation

public final class BrewMDMDaemonPolicyRefreshClient: BrewMDMDaemonPolicyRefreshRequesting,
    @unchecked Sendable
{
    private let machServiceName: BrewMDMDaemonPolicyRefreshMachServiceName
    private let daemonIdentity: BrewMDMCodeSigningIdentity
    public init(
        machServiceName: BrewMDMDaemonPolicyRefreshMachServiceName,
        daemonIdentity: BrewMDMCodeSigningIdentity
    ) {
        self.machServiceName = machServiceName
        self.daemonIdentity = daemonIdentity
    }
    public func refreshPolicy() async throws {
        let identifier = UUID()
        let connection = NSXPCConnection(machServiceName: machServiceName.rawValue)
        connection.remoteObjectInterface = NSXPCInterface(
            with: BrewMDMDaemonPolicyRefreshXPCProtocol.self
        )
        connection.setCodeSigningRequirement(daemonIdentity.designatedRequirement)
        let resolver = BrewMDMDaemonPolicyRefreshResolution(connection: connection)
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                // The cancellation handler can fire before this point. When it
                // has, install resumes the continuation itself and returns
                // false, and no connection is activated and no request is sent.
                guard resolver.install(continuation) else { return }
                connection.interruptionHandler = { resolver.resume(.failure(.connectionUnavailable)) }
                connection.invalidationHandler = { resolver.resume(.failure(.connectionUnavailable)) }
                connection.activate()
                guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                    resolver.resume(.failure(.connectionUnavailable))
                }) as? BrewMDMDaemonPolicyRefreshXPCProtocol else {
                    resolver.resume(.failure(.connectionUnavailable))
                    return
                }
                proxy.refresh(.init(requestIdentifier: identifier)) { reply in
                    do {
                        _ = try BrewMDMDaemonPolicyRefreshReplyValidator.validate(reply, for: identifier)
                        resolver.resume(.success(()))
                    } catch let error as BrewMDMDaemonPolicyRefreshClientError {
                        resolver.resume(.failure(error))
                    } catch {
                        resolver.resume(.failure(.invalidReply))
                    }
                }
            }
        }, onCancel: {
            resolver.resume(.failure(.connectionUnavailable))
        })
    }
}

private final class BrewMDMDaemonPolicyRefreshResolution: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var connection: NSXPCConnection?
    private var pending: Result<Void, BrewMDMDaemonPolicyRefreshClientError>?
    private var resolved = false

    init(connection: NSXPCConnection) { self.connection = connection }

    /// Returns false when this call was already resolved before the
    /// continuation existed, which is what a cancellation arriving ahead of the
    /// continuation looks like. The continuation is resumed here in that case,
    /// and the caller must not activate the connection or send a request.
    func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock()
        guard let pending else {
            self.continuation = continuation
            lock.unlock()
            return true
        }
        self.pending = nil
        let connection = connection
        self.connection = nil
        lock.unlock()
        connection?.invalidate()
        Self.deliver(pending, to: continuation)
        return false
    }

    func resume(_ result: Result<Void, BrewMDMDaemonPolicyRefreshClientError>) {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        resolved = true
        guard let continuation else {
            // Hold the outcome, and the connection, for install to settle.
            pending = result
            lock.unlock()
            return
        }
        let connection = connection
        self.continuation = nil
        self.connection = nil
        lock.unlock()
        connection?.interruptionHandler = nil
        connection?.invalidationHandler = nil
        connection?.invalidate()
        Self.deliver(result, to: continuation)
    }

    private static func deliver(
        _ result: Result<Void, BrewMDMDaemonPolicyRefreshClientError>,
        to continuation: CheckedContinuation<Void, Error>
    ) {
        switch result {
        case .success: continuation.resume()
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}
