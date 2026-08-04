import Foundation

public final class BrewMDMDaemonStatusClient: BrewMDMDaemonStatusRequesting,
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
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                resolver.resume(.failure(.connectionUnavailable))
            }) as? BrewMDMDaemonStatusXPCProtocol else {
                resolver.resume(.failure(.connectionUnavailable))
                return
            }
            proxy.status(request) { reply in
                do {
                    resolver.resume(.success(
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
        case let .success(value):
            continuation?.resume(returning: value)
        case let .failure(error):
            continuation?.resume(throwing: error)
        }
    }
}
