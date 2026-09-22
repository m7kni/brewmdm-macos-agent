import BrewMDMProtocol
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

public final class BrewMDMRootHelperDeviceIdentityClient:
    BrewMDMRootHelperDeviceIdentityRequesting, @unchecked Sendable
{
    private let machServiceName: BrewMDMRootHelperDeviceIdentityMachServiceName
    private let rootHelperIdentity: BrewMDMCodeSigningIdentity

    public init(
        machServiceName: BrewMDMRootHelperDeviceIdentityMachServiceName,
        rootHelperIdentity: BrewMDMCodeSigningIdentity
    ) {
        self.machServiceName = machServiceName
        self.rootHelperIdentity = rootHelperIdentity
    }

    public func identity() async throws -> BrewMDMRootHelperDeviceIdentityResult {
        let requestIdentifier = UUID()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            requestIdentifier: requestIdentifier
        )
        return try await perform(request: request) { proxy, resolver in
            proxy.identity(request) { reply in
                do {
                    resolver.resume(.success(
                        try BrewMDMRootHelperDeviceIdentityReplyValidator.validateIdentity(
                            reply,
                            for: requestIdentifier
                        )
                    ))
                } catch let error as BrewMDMRootHelperDeviceIdentityClientError {
                    resolver.resume(.failure(error))
                } catch {
                    resolver.resume(.failure(.connectionUnavailable))
                }
            }
        }
    }

    public func sign(
        message: Data,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose
    ) async throws -> BrewMDMRootHelperDeviceIdentitySigningResult {
        guard BrewMDMRootHelperDeviceIdentityContract.messageIsValid(message) else {
            throw BrewMDMRootHelperDeviceIdentityClientError.invalidRequest
        }
        let requestIdentifier = UUID()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            requestIdentifier: requestIdentifier,
            purpose: purpose,
            message: message
        )
        return try await perform(request: request) { proxy, resolver in
            proxy.sign(request) { reply in
                do {
                    resolver.resume(.success(
                        try BrewMDMRootHelperDeviceIdentityReplyValidator.validateSignature(
                            reply,
                            for: requestIdentifier,
                            message: message
                        )
                    ))
                } catch let error as BrewMDMRootHelperDeviceIdentityClientError {
                    resolver.resume(.failure(error))
                } catch {
                    resolver.resume(.failure(.connectionUnavailable))
                }
            }
        }
    }

    public func prepareSign(
        _ value: BrewMDMPreauthorisedPrepareRequest
    ) async throws -> BrewMDMPreauthorisedPrepareSigningResult {
        let requestIdentifier = UUID()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            requestIdentifier: requestIdentifier,
            prepareRequest: value
        )
        return try await perform(request: request) { proxy, resolver in
            proxy.prepareSign(request) { reply in
                do {
                    resolver.resume(.success(
                        try BrewMDMRootHelperDeviceIdentityReplyValidator
                            .validatePrepareSignature(
                                reply,
                                for: requestIdentifier,
                                request: value
                            )
                    ))
                } catch let error as BrewMDMRootHelperDeviceIdentityClientError {
                    resolver.resume(.failure(error))
                } catch {
                    resolver.resume(.failure(.connectionUnavailable))
                }
            }
        }
    }

    public func verifyPrepareResponse(_ response: Data) async throws -> Data {
        guard !response.isEmpty,
              response.count <= DeviceAuthenticationV2Limits.enrollmentIngressBytes
        else {
            throw BrewMDMRootHelperDeviceIdentityClientError.invalidRequest
        }
        let requestIdentifier = UUID()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            requestIdentifier: requestIdentifier,
            prepareResponse: response
        )
        return try await perform(request: request) { proxy, resolver in
            proxy.verifyPrepareResponse(request) { reply in
                do {
                    resolver.resume(.success(
                        try BrewMDMRootHelperDeviceIdentityReplyValidator
                            .validatePrepareResponse(
                                reply,
                                for: requestIdentifier,
                                response: response
                            )
                    ))
                } catch let error as BrewMDMRootHelperDeviceIdentityClientError {
                    resolver.resume(.failure(error))
                } catch {
                    resolver.resume(.failure(.connectionUnavailable))
                }
            }
        }
    }

    public func releasePrepareBindingAfterTerminal() async throws {
        let requestIdentifier = UUID()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            releasePrepareBindingAfterTerminal: requestIdentifier
        )
        return try await perform(request: request) { proxy, resolver in
            proxy.releasePrepareBindingAfterTerminal(request) { reply in
                do {
                    try BrewMDMRootHelperDeviceIdentityReplyValidator.validatePrepareRelease(
                        reply,
                        for: requestIdentifier
                    )
                    resolver.resume(.success(()))
                } catch let error as BrewMDMRootHelperDeviceIdentityClientError {
                    resolver.resume(.failure(error))
                } catch {
                    resolver.resume(.failure(.connectionUnavailable))
                }
            }
        }
    }

    private func perform<Value: Sendable>(
        request _: BrewMDMRootHelperDeviceIdentityXPCRequest,
        invoke: @escaping @Sendable (
            BrewMDMRootHelperDeviceIdentityXPCProtocol,
            BrewMDMRootHelperDeviceIdentityContinuationResolver<Value>
        ) -> Void
    ) async throws -> Value {
        let connection = NSXPCConnection(
            machServiceName: machServiceName.rawValue,
            options: .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(
            with: BrewMDMRootHelperDeviceIdentityXPCProtocol.self
        )
        connection.setCodeSigningRequirement(rootHelperIdentity.designatedRequirement)

        let resolver = BrewMDMRootHelperDeviceIdentityContinuationResolver<Value>(
            connection: connection
        )
        return try await resolver.waitForReply {
            connection.interruptionHandler = {
                resolver.resume(.failure(.connectionUnavailable))
            }
            connection.invalidationHandler = {
                resolver.resume(.failure(.connectionUnavailable))
            }
            connection.activate()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                resolver.resume(.failure(.connectionUnavailable))
            }) as? BrewMDMRootHelperDeviceIdentityXPCProtocol
            else {
                resolver.resume(.failure(.connectionUnavailable))
                return
            }
            invoke(proxy, resolver)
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

final class BrewMDMRootHelperDeviceIdentityContinuationResolver<Value: Sendable>:
    @unchecked Sendable
{
    private let resolution = BrewMDMRootHelperSingleResolution()
    private var continuation: CheckedContinuation<Value, Error>?
    private var connection: NSXPCConnection?
    private let lock = NSLock()

    init(connection: NSXPCConnection) {
        self.connection = connection
    }

    func waitForReply(
        _ sendRequest: @escaping () -> Void
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard install(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                sendRequest()
            }
        } onCancel: {
            cancel()
        }
    }

    private func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.withLock {
            guard self.continuation == nil, connection != nil else { return false }
            self.continuation = continuation
            return true
        }
    }

    func resume(_ result: Result<Value, BrewMDMRootHelperDeviceIdentityClientError>) {
        guard resolution.claim() else { return }
        finish(result.mapError { $0 as Error })
    }

    func cancel() {
        guard resolution.claim() else { return }
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Value, Error>) {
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
