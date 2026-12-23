import BrewMDMBuild
import Foundation

public enum BrewMDMDaemonPolicyRefreshOutcome: String, Equatable, Sendable {
    case refreshed
    case refused
    case failed
    /// The control plane answered that this device has no assigned policy.
    case noPolicyAssigned
}

public enum BrewMDMDaemonPolicyRefreshClientError: Error, Equatable, Sendable {
    case connectionUnavailable
    case replyMismatch
    case invalidReply
    case refused
    case failed
    case noPolicyAssigned
}

public struct BrewMDMDaemonPolicyRefreshMachServiceName: Equatable, Sendable {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        guard !rawValue.isEmpty, rawValue.unicodeScalars.allSatisfy(allowed.contains) else {
            throw BrewMDMRootHelperConfigurationError.invalidMachServiceName
        }
        self.rawValue = rawValue
    }
}

public enum BrewMDMDaemonPolicyRefreshContract {
    public static let machServiceName =
        "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).daemon.policy-refresh"
}

public struct BrewMDMDaemonPolicyRefreshLaunchConfiguration: Sendable {
    public let machServiceName: BrewMDMDaemonPolicyRefreshMachServiceName
    public let clientIdentity: BrewMDMCodeSigningIdentity
    public let daemonIdentity: BrewMDMCodeSigningIdentity

    public static func make(
        signingInfo: any BrewMDMSelfSigningInfoProviding
    ) throws -> Self {
        let selfIdentity = try signingInfo.selfSigningInfo()
        guard selfIdentity.bundleIdentifier == BrewMDMExecutableContract.daemonBundleIdentifier else {
            throw BrewMDMDaemonStatusError.invalidMachServiceName
        }
        let containmentBundleIdentifier =
            "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).containment"
        return try Self(
            machServiceName: BrewMDMDaemonPolicyRefreshMachServiceName(
                BrewMDMDaemonPolicyRefreshContract.machServiceName
            ),
            clientIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: containmentBundleIdentifier
            ),
            daemonIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.daemonBundleIdentifier
            )
        )
    }
}

public struct BrewMDMContainmentPolicyRefreshLaunchConfiguration: Sendable {
    public let machServiceName: BrewMDMDaemonPolicyRefreshMachServiceName
    public let daemonIdentity: BrewMDMCodeSigningIdentity

    public static func make(
        signingInfo: any BrewMDMSelfSigningInfoProviding
    ) throws -> Self {
        let selfIdentity = try signingInfo.selfSigningInfo()
        let containmentBundleIdentifier =
            "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).containment"
        guard selfIdentity.bundleIdentifier == containmentBundleIdentifier else {
            throw BrewMDMDaemonStatusError.invalidMachServiceName
        }
        return try Self(
            machServiceName: BrewMDMDaemonPolicyRefreshMachServiceName(
                BrewMDMDaemonPolicyRefreshContract.machServiceName
            ),
            daemonIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.daemonBundleIdentifier
            )
        )
    }
}

public protocol BrewMDMDaemonPolicyRefreshRequesting: Sendable {
    func refreshPolicy() async throws
}

public protocol BrewMDMDaemonPolicyRefreshPerforming: Sendable {
    func refreshPolicy() async -> BrewMDMDaemonPolicyRefreshOutcome
}

package actor BrewMDMDaemonPolicyRefreshCoalescer {
    /// A bounded number of containment calls may await a daemon refresh already
    /// in flight. Further callers retain the existing refused outcome and take
    /// the executor's direct-mint fallback path.
    package static let maximumWaiters = 8

    private let performer: any BrewMDMDaemonPolicyRefreshPerforming
    private var inFlight: Task<BrewMDMDaemonPolicyRefreshOutcome, Never>?
    private var waiters: [UUID: CheckedContinuation<BrewMDMDaemonPolicyRefreshOutcome, Never>] = [:]
#if DEBUG
    private var waiterCountObserver: (Int, CheckedContinuation<Void, Never>)?
#endif

    package init(performer: any BrewMDMDaemonPolicyRefreshPerforming) {
        self.performer = performer
    }

    package func refreshPolicy() async -> BrewMDMDaemonPolicyRefreshOutcome {
        if inFlight != nil {
            guard waiters.count < Self.maximumWaiters else { return .refused }
            let token = UUID()
            return await withTaskCancellationHandler(operation: {
                await withCheckedContinuation { continuation in
                    waiters[token] = continuation
                    notifyWaiterCountObserver()
                }
            }, onCancel: {
                Task { await self.cancelWaiter(token) }
            })
        }

        let performer = performer
        let refresh = Task { await performer.refreshPolicy() }
        inFlight = refresh
        let outcome = await refresh.value
        finishWaiters(with: outcome)
        inFlight = nil
        return outcome
    }

    #if DEBUG
    package func waitUntilActiveWaiterCount(_ count: Int) async {
        guard waiters.count != count else { return }
        precondition(waiterCountObserver == nil)
        await withCheckedContinuation { waiterCountObserver = (count, $0) }
    }
    #endif

    private func cancelWaiter(_ token: UUID) {
        guard let waiter = waiters.removeValue(forKey: token) else { return }
        notifyWaiterCountObserver()
        waiter.resume(returning: .refused)
    }

    private func finishWaiters(with outcome: BrewMDMDaemonPolicyRefreshOutcome) {
        let pending = waiters.values
        waiters = [:]
        notifyWaiterCountObserver()
        for waiter in pending { waiter.resume(returning: outcome) }
    }

    private func notifyWaiterCountObserver() {
        #if DEBUG
        guard let observer = waiterCountObserver, observer.0 == waiters.count else { return }
        waiterCountObserver = nil
        observer.1.resume()
        #endif
    }
}

@objc public protocol BrewMDMDaemonPolicyRefreshXPCProtocol {
    func refresh(
        _ request: BrewMDMDaemonPolicyRefreshXPCRequest,
        reply: @escaping (BrewMDMDaemonPolicyRefreshXPCReply) -> Void
    )
}

public final class BrewMDMDaemonPolicyRefreshXPCRequest: NSObject, NSSecureCoding {
    public static let supportsSecureCoding = true
    public let requestIdentifier: UUID
    public init(requestIdentifier: UUID) { self.requestIdentifier = requestIdentifier }
    public required init?(coder: NSCoder) {
        guard let value = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID?
        else { return nil }
        requestIdentifier = value
    }
    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    }
}

public final class BrewMDMDaemonPolicyRefreshXPCReply: NSObject, NSSecureCoding {
    public static let supportsSecureCoding = true
    public let requestIdentifier: UUID
    public let outcome: BrewMDMDaemonPolicyRefreshOutcome
    public init(requestIdentifier: UUID, outcome: BrewMDMDaemonPolicyRefreshOutcome) {
        self.requestIdentifier = requestIdentifier
        self.outcome = outcome
    }
    public required init?(coder: NSCoder) {
        guard
            let identifier = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID?,
            let rawOutcome = coder.decodeObject(of: NSString.self, forKey: "outcome") as String?,
            let outcome = BrewMDMDaemonPolicyRefreshOutcome(rawValue: rawOutcome)
        else { return nil }
        requestIdentifier = identifier
        self.outcome = outcome
    }
    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
        coder.encode(outcome.rawValue as NSString, forKey: "outcome")
    }
}

public enum BrewMDMDaemonPolicyRefreshReplyValidator {
    public static func validate(
        _ reply: BrewMDMDaemonPolicyRefreshXPCReply,
        for requestIdentifier: UUID
    ) throws -> BrewMDMDaemonPolicyRefreshOutcome {
        guard reply.requestIdentifier == requestIdentifier else {
            throw BrewMDMDaemonPolicyRefreshClientError.replyMismatch
        }
        switch reply.outcome {
        case .refreshed: return .refreshed
        case .refused: throw BrewMDMDaemonPolicyRefreshClientError.refused
        case .failed: throw BrewMDMDaemonPolicyRefreshClientError.failed
        case .noPolicyAssigned: throw BrewMDMDaemonPolicyRefreshClientError.noPolicyAssigned
        }
    }
}

public final class BrewMDMDaemonPolicyRefreshXPCService: NSObject,
    BrewMDMDaemonPolicyRefreshXPCProtocol, @unchecked Sendable
{
    private let coalescer: BrewMDMDaemonPolicyRefreshCoalescer

    public init(performer: any BrewMDMDaemonPolicyRefreshPerforming) {
        coalescer = BrewMDMDaemonPolicyRefreshCoalescer(performer: performer)
    }

    package init(coalescer: BrewMDMDaemonPolicyRefreshCoalescer) {
        self.coalescer = coalescer
    }

    public func refresh(
        _ request: BrewMDMDaemonPolicyRefreshXPCRequest,
        reply: @escaping (BrewMDMDaemonPolicyRefreshXPCReply) -> Void
    ) {
        let requestIdentifier = request.requestIdentifier
        let sink = BrewMDMDaemonPolicyRefreshReplySink(reply)
        Task {
            sink.send(BrewMDMDaemonPolicyRefreshXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: await coalescer.refreshPolicy()
            ))
        }
    }
}

private final class BrewMDMDaemonPolicyRefreshReplySink: @unchecked Sendable {
    private let reply: (BrewMDMDaemonPolicyRefreshXPCReply) -> Void

    init(_ reply: @escaping (BrewMDMDaemonPolicyRefreshXPCReply) -> Void) {
        self.reply = reply
    }

    func send(_ value: BrewMDMDaemonPolicyRefreshXPCReply) { reply(value) }
}
