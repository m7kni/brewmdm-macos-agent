import BrewMDMXPC
import Foundation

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

    public init(
        authorizer: any BrewMDMRootHelperAuthorizing,
        statusOperation: any BrewMDMRootHelperStatusPerforming = BrewMDMStaticRootHelperStatusOperation()
    ) {
        self.authorizer = authorizer
        self.statusOperation = statusOperation
    }

    func handleStatus(for peer: BrewMDMTrustedPeerIdentity) -> BrewMDMRootHelperOutcome {
        guard authorizer.authorize(peer, for: .status) else { return .denied }
        return statusOperation.performStatus()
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
        let outcome = requestGate.claim() ? service.handleStatus(for: peer) : .denied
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
        }
    }
}

public final class BrewMDMRootHelperDeviceIdentityService: @unchecked Sendable {
    private let authorizer: any BrewMDMRootHelperDeviceIdentityAuthorizing
    private let custody: any BrewMDMRootHelperDeviceIdentityCustody

    public init(
        authorizer: any BrewMDMRootHelperDeviceIdentityAuthorizing,
        custody: any BrewMDMRootHelperDeviceIdentityCustody
    ) {
        self.authorizer = authorizer
        self.custody = custody
    }

    func handleIdentity(
        for peer: BrewMDMTrustedPeerIdentity
    ) -> BrewMDMRootHelperDeviceIdentityServiceResult {
        guard authorizer.authorize(peer: peer, operation: .identity, purpose: nil) else {
            return .failure(.denied)
        }
        do {
            return .identity(try custody.identity())
        } catch {
            return .failure(.custodyUnavailable)
        }
    }

    func handleSign(
        message: Data,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose,
        for peer: BrewMDMTrustedPeerIdentity
    ) -> BrewMDMRootHelperDeviceIdentityServiceResult {
        guard authorizer.authorize(
            peer: peer,
            operation: .sign,
            purpose: purpose
        ) else {
            return .failure(.denied)
        }
        guard BrewMDMRootHelperDeviceIdentityContract.messageIsValid(message) else {
            return .failure(.invalidRequest)
        }
        do {
            return .signature(try custody.sign(message: message, purpose: purpose))
        } catch let error as BrewMDMRootHelperDeviceIdentityCustodyError {
            switch error {
            case .custodyUnavailable:
                return .failure(.custodyUnavailable)
            case .signingFailed:
                return .failure(.signingFailed)
            }
        } catch {
            return .failure(.signingFailed)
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

final class BrewMDMRootHelperRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !used else { return false }
        used = true
        return true
    }
}
