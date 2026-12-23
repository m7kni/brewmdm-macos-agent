import BrewMDMXPC
import BrewMDMLogging
import Foundation
import Synchronization

public protocol BrewMDMRootHelperAuthorizing: Sendable {
    func authorize(_ peer: BrewMDMTrustedPeerIdentity, for operation: BrewMDMRootHelperOperation) -> Bool
}

public protocol BrewMDMRootHelperStatusPerforming: Sendable {
    func performStatus() -> BrewMDMRootHelperOutcome
}

public struct BrewMDMStaticRootHelperStatusOperation: BrewMDMRootHelperStatusPerforming {
    public init() {}

    public func performStatus() -> BrewMDMRootHelperOutcome {
        .available
    }
}

public final class BrewMDMRootHelperService: @unchecked Sendable {
    private let authorizer: any BrewMDMRootHelperAuthorizing
    private let statusOperation: any BrewMDMRootHelperStatusPerforming
    private let logger: any BrewMDMEndpointLogging

    public init(
        authorizer: any BrewMDMRootHelperAuthorizing,
        statusOperation: any BrewMDMRootHelperStatusPerforming = BrewMDMStaticRootHelperStatusOperation()
    ) {
        self.authorizer = authorizer
        self.statusOperation = statusOperation
        logger = BrewMDMDiscardingEndpointLogger()
    }

    package init(
        authorizer: any BrewMDMRootHelperAuthorizing,
        statusOperation: any BrewMDMRootHelperStatusPerforming = BrewMDMStaticRootHelperStatusOperation(),
        logger: any BrewMDMEndpointLogging
    ) {
        self.authorizer = authorizer
        self.statusOperation = statusOperation
        self.logger = logger
    }

    func handleStatus(for peer: BrewMDMTrustedPeerIdentity) -> BrewMDMRootHelperOutcome {
        let outcome: BrewMDMRootHelperOutcome
        if authorizer.authorize(peer, for: .status) {
            outcome = statusOperation.performStatus()
        } else {
            outcome = .denied
        }
        recordStatusOutcome(outcome)
        return outcome
    }

    func recordStatusOutcome(_ outcome: BrewMDMRootHelperOutcome) {
        switch outcome {
        case .available:
            logger.record(BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestCompleted,
                disposition: .available
            ))
        case .denied:
            logger.record(BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestRefused,
                cause: .denied
            ))
        }
    }
}

public final class BrewMDMRootHelperXPCService: NSObject, BrewMDMRootHelperXPCProtocol, @unchecked Sendable {
    private let service: BrewMDMRootHelperService
    private let peer: BrewMDMTrustedPeerIdentity
    private let requestGate = BrewMDMRootHelperRequestGate()

    public init(service: BrewMDMRootHelperService, peer: BrewMDMTrustedPeerIdentity) {
        self.service = service
        self.peer = peer
    }

    public func status(
        _ request: BrewMDMRootHelperXPCRequest,
        reply: @escaping (BrewMDMRootHelperXPCReply) -> Void
    ) {
        // The XPC protocol has no caller-controlled operation, executable, argv,
        // path, descriptor, or caller-identity field. This exported object belongs
        // to one authenticated connection and permits one idempotent status call.
        let outcome: BrewMDMRootHelperOutcome
        if requestGate.claim() {
            outcome = service.handleStatus(for: peer)
        } else {
            outcome = .denied
            service.recordStatusOutcome(outcome)
        }
        reply(BrewMDMRootHelperXPCReply(
            requestIdentifier: request.requestIdentifier,
            outcome: outcome
        ))
    }
}

public enum BrewMDMRootHelperDeviceIdentityCustodyError: Error, Equatable, Sendable {
    case custodyUnavailable
    case signingFailed
}

public protocol BrewMDMRootHelperDeviceIdentityAuthorizing: Sendable {
    func authorize(
        peer: BrewMDMTrustedPeerIdentity,
        operation: BrewMDMRootHelperDeviceIdentityOperation,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose?
    ) -> Bool
}

public protocol BrewMDMRootHelperDeviceIdentityCustody: Sendable {
    func identity() throws -> BrewMDMRootHelperDeviceIdentityResult
    func sign(
        message: Data,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose
    ) throws -> BrewMDMRootHelperDeviceIdentitySigningResult
}

public struct BrewMDMClosedDeviceIdentityAuthorizer:
    BrewMDMRootHelperDeviceIdentityAuthorizing
{
    private let expectedUserIdentifier: uid_t
    private let expectedGroupIdentifier: gid_t

    public init(expectedUserIdentifier: uid_t, expectedGroupIdentifier: gid_t) {
        self.expectedUserIdentifier = expectedUserIdentifier
        self.expectedGroupIdentifier = expectedGroupIdentifier
    }

    public func authorize(
        peer: BrewMDMTrustedPeerIdentity,
        operation: BrewMDMRootHelperDeviceIdentityOperation,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose?
    ) -> Bool {
        // Root is the script runner. It needs this Mac's public key and nothing else.
        if peer.effectiveUserIdentifier == 0, peer.effectiveGroupIdentifier == 0 {
            return operation == .identity && purpose == nil
        }
        guard peer.effectiveUserIdentifier == expectedUserIdentifier,
              peer.effectiveGroupIdentifier == expectedGroupIdentifier
        else {
            return false
        }
        switch operation {
        case .identity:
            return purpose == nil
        case .sign:
            return purpose != nil
        }
    }
}

public final class BrewMDMRootHelperDeviceIdentityService: @unchecked Sendable {
    private let authorizer: any BrewMDMRootHelperDeviceIdentityAuthorizing
    private let custody: any BrewMDMRootHelperDeviceIdentityCustody
    private let logger: any BrewMDMEndpointLogging

    public init(
        authorizer: any BrewMDMRootHelperDeviceIdentityAuthorizing,
        custody: any BrewMDMRootHelperDeviceIdentityCustody
    ) {
        self.authorizer = authorizer
        self.custody = custody
        logger = BrewMDMDiscardingEndpointLogger()
    }

    package init(
        authorizer: any BrewMDMRootHelperDeviceIdentityAuthorizing,
        custody: any BrewMDMRootHelperDeviceIdentityCustody,
        logger: any BrewMDMEndpointLogging
    ) {
        self.authorizer = authorizer
        self.custody = custody
        self.logger = logger
    }

    func handleIdentity(
        for peer: BrewMDMTrustedPeerIdentity
    ) -> BrewMDMRootHelperDeviceIdentityServiceResult {
        let result: BrewMDMRootHelperDeviceIdentityServiceResult
        var errorType: BrewMDMEndpointLogErrorType?
        if !authorizer.authorize(peer: peer, operation: .identity, purpose: nil) {
            result = .failure(.denied)
        } else {
            do {
                result = .identity(try custody.identity())
            } catch {
                result = .failure(.custodyUnavailable)
                errorType = Self.refusalErrorType(error)
            }
        }
        recordDeviceIdentityResult(result, stage: .deviceIdentity, errorType: errorType)
        return result
    }

    func handleSign(
        message: Data,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose,
        for peer: BrewMDMTrustedPeerIdentity
    ) -> BrewMDMRootHelperDeviceIdentityServiceResult {
        let result: BrewMDMRootHelperDeviceIdentityServiceResult
        var errorType: BrewMDMEndpointLogErrorType?
        if !authorizer.authorize(
            peer: peer,
            operation: .sign,
            purpose: purpose
        ) {
            result = .failure(.denied)
        } else if !BrewMDMRootHelperDeviceIdentityContract.messageIsValid(message) {
            result = .failure(.invalidRequest)
        } else {
            do {
                result = .signature(try custody.sign(message: message, purpose: purpose))
            } catch {
                switch error as? BrewMDMRootHelperDeviceIdentityCustodyError {
                case .custodyUnavailable?:
                    result = .failure(.custodyUnavailable)
                case .signingFailed?, nil:
                    result = .failure(.signingFailed)
                }
                errorType = Self.refusalErrorType(error)
            }
        }
        recordDeviceIdentityResult(result, stage: .deviceSign, errorType: errorType)
        return result
    }

    func recordDeviceIdentityOutcome(_ outcome: BrewMDMRootHelperDeviceIdentityOutcome) {
        recordDeviceIdentityResult(.failure(outcome))
    }

    private static func refusalErrorType(_ error: any Error) -> BrewMDMEndpointLogErrorType {
        // Do not include an error's value, description, domain or numeric status.
        if let custodyError = error as? BrewMDMRootHelperDeviceIdentityCustodyError {
            switch custodyError {
            case .custodyUnavailable: return .identityCustodyUnavailable
            case .signingFailed: return .identitySigningFailed
            }
        }
        switch error {
        case is BrewMDMSystemKeychainDeviceIdentityRecoveryFailure: return .keychainSigningProbe
        default: return .unclassified
        }
    }

    private func recordDeviceIdentityResult(
        _ result: BrewMDMRootHelperDeviceIdentityServiceResult,
        stage: BrewMDMEndpointLogStage? = nil,
        errorType: BrewMDMEndpointLogErrorType? = nil
    ) {
        switch result {
        case .identity, .signature:
            logger.record(BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestCompleted,
                disposition: .succeeded
            ))
        case let .failure(outcome):
            let cause: BrewMDMEndpointLogCause
            switch outcome {
            case .success:
                return
            case .denied:
                cause = .denied
            case .invalidRequest:
                cause = .invalidRequest
            case .custodyUnavailable:
                cause = .custodyUnavailable
            case .signingFailed:
                cause = .signingFailed
            }
            logger.record(BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestRefused,
                stage: stage,
                cause: cause,
                errorType: errorType
            ))
        }
    }
}

enum BrewMDMRootHelperDeviceIdentityServiceResult: Equatable, Sendable {
    case identity(BrewMDMRootHelperDeviceIdentityResult)
    case signature(BrewMDMRootHelperDeviceIdentitySigningResult)
    case failure(BrewMDMRootHelperDeviceIdentityOutcome)

    func xpcReply(requestIdentifier: UUID) -> BrewMDMRootHelperDeviceIdentityXPCReply {
        switch self {
        case let .identity(value):
            return BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: .success,
                custodyIdentifier: value.custodyIdentifier,
                publicKeyX963: value.publicKeyX963
            )
        case let .signature(value):
            return BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: .success,
                custodyIdentifier: value.custodyIdentifier,
                publicKeyX963: value.publicKeyX963,
                signatureP1363: value.signatureP1363
            )
        case let .failure(outcome):
            return BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: outcome
            )
        }
    }
}

public final class BrewMDMRootHelperDeviceIdentityXPCService: NSObject,
    BrewMDMRootHelperDeviceIdentityXPCProtocol, @unchecked Sendable
{
    private let service: BrewMDMRootHelperDeviceIdentityService
    private let peer: BrewMDMTrustedPeerIdentity
    private let requestGate = BrewMDMRootHelperRequestGate()

    public init(
        service: BrewMDMRootHelperDeviceIdentityService,
        peer: BrewMDMTrustedPeerIdentity
    ) {
        self.service = service
        self.peer = peer
    }

    public func identity(
        _ request: BrewMDMRootHelperDeviceIdentityXPCRequest,
        reply: @escaping (BrewMDMRootHelperDeviceIdentityXPCReply) -> Void
    ) {
        guard requestGate.claim() else {
            service.recordDeviceIdentityOutcome(.denied)
            reply(BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: request.requestIdentifier,
                outcome: .denied
            ))
            return
        }
        guard request.operation == .identity,
              request.purpose == nil,
              request.message == nil
        else {
            service.recordDeviceIdentityOutcome(.invalidRequest)
            reply(BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: request.requestIdentifier,
                outcome: .invalidRequest
            ))
            return
        }
        reply(service.handleIdentity(for: peer).xpcReply(
            requestIdentifier: request.requestIdentifier
        ))
    }

    public func sign(
        _ request: BrewMDMRootHelperDeviceIdentityXPCRequest,
        reply: @escaping (BrewMDMRootHelperDeviceIdentityXPCReply) -> Void
    ) {
        guard requestGate.claim() else {
            service.recordDeviceIdentityOutcome(.denied)
            reply(BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: request.requestIdentifier,
                outcome: .denied
            ))
            return
        }
        guard request.operation == .sign,
              let purpose = request.purpose,
              let message = request.message,
              BrewMDMRootHelperDeviceIdentityContract.messageIsValid(message)
        else {
            service.recordDeviceIdentityOutcome(.invalidRequest)
            reply(BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: request.requestIdentifier,
                outcome: .invalidRequest
            ))
            return
        }
        reply(service.handleSign(
            message: message,
            purpose: purpose,
            for: peer
        ).xpcReply(requestIdentifier: request.requestIdentifier))
    }
}

final class BrewMDMRootHelperRequestGate: Sendable {
    private let used = Mutex(false)

    func claim() -> Bool {
        used.withLock {
            guard !$0 else { return false }
            $0 = true
            return true
        }
    }
}
