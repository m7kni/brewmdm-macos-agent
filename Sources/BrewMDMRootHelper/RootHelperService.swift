import BrewMDMXPC
import BrewMDMLogging
import BrewMDMProtocol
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
        case .prepareSign:
            return purpose == nil
        case .prepareVerify:
            return purpose == nil
        case .prepareRelease:
            return purpose == nil
        }
    }
}

public final class BrewMDMRootHelperDeviceIdentityService: @unchecked Sendable {
    private let authorizer: any BrewMDMRootHelperDeviceIdentityAuthorizing
    private let custody: any BrewMDMRootHelperDeviceIdentityCustody
    private let prepareSigner: BrewMDMPreauthorisedPrepareSigner?
    private let prepareVerifier: BrewMDMPreauthorisedResponseVerifier?
    private let logger: any BrewMDMEndpointLogging

    public init(
        authorizer: any BrewMDMRootHelperDeviceIdentityAuthorizing,
        custody: any BrewMDMRootHelperDeviceIdentityCustody
    ) {
        self.authorizer = authorizer
        self.custody = custody
        prepareSigner = nil
        prepareVerifier = nil
        logger = BrewMDMDiscardingEndpointLogger()
    }

    package init(
        authorizer: any BrewMDMRootHelperDeviceIdentityAuthorizing,
        custody: any BrewMDMRootHelperDeviceIdentityCustody,
        prepareSigner: BrewMDMPreauthorisedPrepareSigner? = nil,
        prepareVerifier: BrewMDMPreauthorisedResponseVerifier? = nil,
        logger: any BrewMDMEndpointLogging
    ) {
        self.authorizer = authorizer
        self.custody = custody
        self.prepareSigner = prepareSigner
        self.prepareVerifier = prepareVerifier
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

    func handlePrepareSign(
        _ request: BrewMDMPreauthorisedPrepareRequest,
        for peer: BrewMDMTrustedPeerIdentity
    ) -> BrewMDMRootHelperDeviceIdentityServiceResult {
        let result: BrewMDMRootHelperDeviceIdentityServiceResult
        var stage = BrewMDMEndpointLogStage.prepareSign
        var errorType: BrewMDMEndpointLogErrorType?
        if !authorizer.authorize(peer: peer, operation: .prepareSign, purpose: nil) {
            result = .failure(.denied)
        } else if let prepareSigner {
            do {
                result = .prepare(try prepareSigner.sign(request) { stage = $0 })
            } catch {
                switch error as? BrewMDMPreauthorisedPrepareBindingError {
                case .invalid?:
                    result = .failure(.invalidRequest)
                case .unavailable?:
                    result = .failure(.custodyUnavailable)
                default:
                    result = .failure(.signingFailed)
                }
                errorType = Self.bindingRefusalErrorType(error)
            }
        } else {
            result = .failure(.custodyUnavailable)
        }
        recordDeviceIdentityResult(result, stage: stage, errorType: errorType)
        return result
    }

    func handlePrepareVerify(
        _ response: Data,
        for peer: BrewMDMTrustedPeerIdentity
    ) -> BrewMDMRootHelperDeviceIdentityServiceResult {
        let result: BrewMDMRootHelperDeviceIdentityServiceResult
        if !authorizer.authorize(peer: peer, operation: .prepareVerify, purpose: nil) {
            result = .failure(.denied)
        } else if let prepareVerifier {
            do {
                _ = try prepareVerifier.verify(response)
                result = .verifiedPrepareResponse(response)
            } catch BrewMDMEnrollmentResponseTrustError.invalidResponse,
                    BrewMDMEnrollmentResponseTrustError.unknownEpoch
            {
                result = .failure(.invalidRequest)
            } catch BrewMDMEnrollmentResponseTrustError.unavailable,
                    BrewMDMEnrollmentResponseTrustError.conflict,
                    BrewMDMEnrollmentResponseTrustError.corrupt,
                    BrewMDMEnrollmentResponseTrustError.unsafeRecord,
                    BrewMDMEnrollmentResponseTrustError.persistence
            {
                result = .failure(.custodyUnavailable)
            } catch {
                result = .failure(.signingFailed)
            }
        } else {
            result = .failure(.custodyUnavailable)
        }
        recordDeviceIdentityResult(result, stage: .prepareVerify)
        return result
    }

    func handlePrepareRelease(
        for peer: BrewMDMTrustedPeerIdentity
    ) -> BrewMDMRootHelperDeviceIdentityServiceResult {
        let result: BrewMDMRootHelperDeviceIdentityServiceResult
        var errorType: BrewMDMEndpointLogErrorType?
        if !authorizer.authorize(peer: peer, operation: .prepareRelease, purpose: nil) {
            result = .failure(.denied)
        } else if let prepareVerifier {
            do {
                try prepareVerifier.releaseAfterDurableTerminal()
                result = .releasedPrepareBinding
            } catch {
                result = .failure(.custodyUnavailable)
                errorType = Self.bindingRefusalErrorType(error)
            }
        } else {
            result = .failure(.custodyUnavailable)
        }
        recordDeviceIdentityResult(result, stage: .prepareRelease, errorType: errorType)
        return result
    }

    /// Closed local class for a prepare-binding refusal, shared by prepare-sign and release so
    /// neither collapses a distinct binding state into the generic `prepare-binding` class.
    private static func bindingRefusalErrorType(_ error: any Error) -> BrewMDMEndpointLogErrorType {
        switch error as? BrewMDMPreauthorisedPrepareBindingError {
        case .absent?: return .prepareBindingAbsent
        case .conflict?: return .prepareBindingConflict
        case .corrupt?: return .prepareBindingCorrupt
        case .unsafeRecord?: return .prepareBindingUnsafeRecord
        case .persistence?: return .prepareBindingPersistence
        default: return refusalErrorType(error)
        }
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
        case is BrewMDMPreauthorisedPrepareBindingError: return .prepareBinding
        case is BrewMDMEnrollmentResponseTrustError: return .enrollmentResponseTrust
        default: return .unclassified
        }
    }

    private func recordDeviceIdentityResult(
        _ result: BrewMDMRootHelperDeviceIdentityServiceResult,
        stage: BrewMDMEndpointLogStage? = nil,
        errorType: BrewMDMEndpointLogErrorType? = nil
    ) {
        switch result {
        case .identity, .signature, .prepare, .verifiedPrepareResponse,
             .releasedPrepareBinding:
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
    case prepare(BrewMDMPreauthorisedPrepareSigningResult)
    case verifiedPrepareResponse(Data)
    case releasedPrepareBinding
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
        case let .prepare(value):
            return BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: .success,
                custodyIdentifier: value.custodyIdentifier,
                publicKeyX963: value.publicKeyX963,
                signatureP1363: value.signatureP1363,
                signedFrames: value.signedFrames,
                declaredEpochs: value.declaredEpochs,
                prepareAttemptNonce: value.prepareAttemptNonce
            )
        case let .verifiedPrepareResponse(response):
            return BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: .success,
                verifiedPrepareResponse: response
            )
        case .releasedPrepareBinding:
            return BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: .success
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

    public func prepareSign(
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
        guard request.operation == .prepareSign,
              request.purpose == nil,
              request.message == nil,
              let prepareRequest = request.prepareRequest
        else {
            service.recordDeviceIdentityOutcome(.invalidRequest)
            reply(BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: request.requestIdentifier,
                outcome: .invalidRequest
            ))
            return
        }
        reply(service.handlePrepareSign(
            prepareRequest,
            for: peer
        ).xpcReply(requestIdentifier: request.requestIdentifier))
    }

    public func verifyPrepareResponse(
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
        guard request.operation == .prepareVerify,
              request.purpose == nil,
              request.message == nil,
              request.prepareRequest == nil,
              let response = request.prepareResponse,
              !response.isEmpty,
              response.count <= DeviceAuthenticationV2Limits.enrollmentIngressBytes
        else {
            service.recordDeviceIdentityOutcome(.invalidRequest)
            reply(BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: request.requestIdentifier,
                outcome: .invalidRequest
            ))
            return
        }
        reply(service.handlePrepareVerify(
            response,
            for: peer
        ).xpcReply(requestIdentifier: request.requestIdentifier))
    }

    public func releasePrepareBindingAfterTerminal(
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
        guard request.operation == .prepareRelease,
              request.purpose == nil,
              request.message == nil,
              request.prepareRequest == nil,
              request.prepareResponse == nil
        else {
            service.recordDeviceIdentityOutcome(.invalidRequest)
            reply(BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: request.requestIdentifier,
                outcome: .invalidRequest
            ))
            return
        }
        reply(service.handlePrepareRelease(for: peer).xpcReply(
            requestIdentifier: request.requestIdentifier
        ))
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
