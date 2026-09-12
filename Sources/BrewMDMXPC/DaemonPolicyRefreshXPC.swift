import BrewMDMBuild
import Foundation

public enum BrewMDMDaemonPolicyRefreshOutcome: String, Equatable, Sendable {
    case refreshed
    case refused
    case failed
}

public enum BrewMDMDaemonPolicyRefreshClientError: Error, Equatable, Sendable {
    case connectionUnavailable
    case replyMismatch
    case invalidReply
    case refused
    case failed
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
        }
    }
}

public final class BrewMDMDaemonPolicyRefreshXPCService: NSObject,
    BrewMDMDaemonPolicyRefreshXPCProtocol, @unchecked Sendable
{
    private let performer: any BrewMDMDaemonPolicyRefreshPerforming
    public init(performer: any BrewMDMDaemonPolicyRefreshPerforming) { self.performer = performer }
    public func refresh(
        _ request: BrewMDMDaemonPolicyRefreshXPCRequest,
        reply: @escaping (BrewMDMDaemonPolicyRefreshXPCReply) -> Void
    ) {
        let requestIdentifier = request.requestIdentifier
        let sink = BrewMDMDaemonPolicyRefreshReplySink(reply)
        Task {
            sink.send(BrewMDMDaemonPolicyRefreshXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: await performer.refreshPolicy()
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
