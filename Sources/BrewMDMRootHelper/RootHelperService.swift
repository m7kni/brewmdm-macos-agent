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

private final class BrewMDMRootHelperRequestGate: @unchecked Sendable {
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
