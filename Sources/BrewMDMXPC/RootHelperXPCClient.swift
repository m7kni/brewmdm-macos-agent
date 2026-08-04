import Foundation

public final class BrewMDMRootHelperClient: BrewMDMRootHelperStatusRequesting, @unchecked Sendable {
    private let machServiceName: BrewMDMRootHelperMachServiceName
    private let rootHelperIdentity: BrewMDMCodeSigningIdentity

    public init(
        machServiceName: BrewMDMRootHelperMachServiceName,
        rootHelperIdentity: BrewMDMCodeSigningIdentity
    ) {
        self.machServiceName = machServiceName
        self.rootHelperIdentity = rootHelperIdentity
    }

    public func status() async throws -> BrewMDMRootHelperOutcome {
        let requestIdentifier = UUID()
        let request = BrewMDMRootHelperXPCRequest(requestIdentifier: requestIdentifier)
        let connection = NSXPCConnection(
            machServiceName: machServiceName.rawValue,
            options: .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(with: BrewMDMRootHelperXPCProtocol.self)
        connection.setCodeSigningRequirement(rootHelperIdentity.designatedRequirement)

        return try await withCheckedThrowingContinuation { continuation in
            let resolver = BrewMDMRootHelperContinuationResolver(continuation, connection: connection)
            connection.interruptionHandler = {
                resolver.resume(.failure(.connectionUnavailable))
            }
            connection.invalidationHandler = {
                resolver.resume(.failure(.connectionUnavailable))
            }
            connection.activate()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                resolver.resume(.failure(BrewMDMRootHelperClientError.connectionUnavailable))
            }) as? BrewMDMRootHelperXPCProtocol
            else {
                resolver.resume(.failure(BrewMDMRootHelperClientError.connectionUnavailable))
                return
            }

            proxy.status(request) { reply in
                do {
                    resolver.resume(.success(try BrewMDMRootHelperReplyValidator.validate(reply.reply, for: requestIdentifier)))
                } catch let error as BrewMDMRootHelperClientError {
                    resolver.resume(.failure(error))
                } catch {
                    resolver.resume(.failure(.connectionUnavailable))
                }
            }
        }
    }
}

private final class BrewMDMRootHelperContinuationResolver<Value: Sendable>: @unchecked Sendable {
    private let resolution = BrewMDMRootHelperSingleResolution()
    private var continuation: CheckedContinuation<Value, Error>?
    private var connection: NSXPCConnection?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<Value, Error>, connection: NSXPCConnection) {
        self.continuation = continuation
        self.connection = connection
    }

    func resume(_ result: Result<Value, BrewMDMRootHelperClientError>) {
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
