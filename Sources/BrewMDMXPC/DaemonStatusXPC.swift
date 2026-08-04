import BrewMDMProtocol
import Foundation

public enum BrewMDMDaemonStatusState: String, Equatable, Sendable {
    case starting
    case awaitingApproval = "awaiting-approval"
    case enrolled
    case failedClosed = "failed-closed"
}

public enum BrewMDMDaemonStatusError: Error, Equatable, Sendable {
    case invalidSnapshot
    case invalidMachServiceName
}

public struct BrewMDMDaemonStatusSnapshot: Equatable, Sendable {
    public let state: BrewMDMDaemonStatusState
    public let verificationURI: String?
    public let locatorCode: String?
    public let expiresAt: UInt64?
    public let locatorRotated: Bool

    public init(state: BrewMDMDaemonStatusState) {
        precondition(state != .awaitingApproval)
        self.state = state
        verificationURI = nil
        locatorCode = nil
        expiresAt = nil
        locatorRotated = false
    }

    public static func awaitingApproval(
        verificationURI: String,
        locatorCode: String,
        expiresAt: UInt64,
        locatorRotated: Bool
    ) throws -> Self {
        guard verificationURI.utf8.count
                <= DeviceAuthenticationV2Limits.verificationUriUtf8Bytes,
              let uri = URL(string: verificationURI),
              uri.absoluteString == verificationURI,
              let components = URLComponents(url: uri, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              locatorCode.count == DeviceAuthenticationV2Limits.locatorCodeCharacters,
              locatorCode.range(
                of: "^[0-9A-HJKMNP-TV-Z]{\(DeviceAuthenticationV2Limits.locatorCodeCharacters)}$",
                options: .regularExpression
              ) != nil,
              expiresAt <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds)
        else {
            throw BrewMDMDaemonStatusError.invalidSnapshot
        }
        return Self(
            state: .awaitingApproval,
            verificationURI: verificationURI,
            locatorCode: locatorCode,
            expiresAt: expiresAt,
            locatorRotated: locatorRotated
        )
    }

    public var hasNoAuthorityMaterial: Bool { true }

    private init(
        state: BrewMDMDaemonStatusState,
        verificationURI: String,
        locatorCode: String,
        expiresAt: UInt64,
        locatorRotated: Bool
    ) {
        self.state = state
        self.verificationURI = verificationURI
        self.locatorCode = locatorCode
        self.expiresAt = expiresAt
        self.locatorRotated = locatorRotated
    }
}

public struct BrewMDMDaemonStatusReply: Equatable, Sendable {
    public let requestIdentifier: UUID
    public let snapshot: BrewMDMDaemonStatusSnapshot

    public init(requestIdentifier: UUID, snapshot: BrewMDMDaemonStatusSnapshot) {
        self.requestIdentifier = requestIdentifier
        self.snapshot = snapshot
    }
}

public enum BrewMDMDaemonStatusClientError: Error, Equatable, Sendable {
    case connectionUnavailable
    case replyMismatch
    case invalidReply
}

public enum BrewMDMDaemonStatusReplyValidator {
    public static func validate(
        _ reply: BrewMDMDaemonStatusReply,
        for requestIdentifier: UUID
    ) throws -> BrewMDMDaemonStatusSnapshot {
        guard reply.requestIdentifier == requestIdentifier else {
            throw BrewMDMDaemonStatusClientError.replyMismatch
        }
        return reply.snapshot
    }
}

public struct BrewMDMDaemonStatusMachServiceName: Equatable, Sendable {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        guard !rawValue.isEmpty,
              rawValue.unicodeScalars.allSatisfy(allowed.contains)
        else {
            throw BrewMDMDaemonStatusError.invalidMachServiceName
        }
        self.rawValue = rawValue
    }
}

public enum BrewMDMDaemonStatusContract {
    public static let machServiceName = "uk.brewmdm.daemon.status"
}

public protocol BrewMDMDaemonStatusRequesting: Sendable {
    func status() async throws -> BrewMDMDaemonStatusSnapshot
}

public protocol BrewMDMDaemonStatusProviding: Sendable {
    func daemonStatus() -> BrewMDMDaemonStatusSnapshot
}

@objc public protocol BrewMDMDaemonStatusXPCProtocol {
    func status(
        _ request: BrewMDMDaemonStatusXPCRequest,
        reply: @escaping (BrewMDMDaemonStatusXPCReply) -> Void
    )
}

public final class BrewMDMDaemonStatusXPCRequest: NSObject, NSSecureCoding {
    public static let supportsSecureCoding = true
    public let requestIdentifier: UUID

    public init(requestIdentifier: UUID) {
        self.requestIdentifier = requestIdentifier
    }

    public required init?(coder: NSCoder) {
        guard let identifier = coder.decodeObject(
            of: NSUUID.self,
            forKey: "requestIdentifier"
        ) as UUID? else {
            return nil
        }
        requestIdentifier = identifier
    }

    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    }
}

public final class BrewMDMDaemonStatusXPCReply: NSObject, NSSecureCoding {
    public static let supportsSecureCoding = true
    public let requestIdentifier: UUID
    public let snapshot: BrewMDMDaemonStatusSnapshot

    public init(requestIdentifier: UUID, snapshot: BrewMDMDaemonStatusSnapshot) {
        self.requestIdentifier = requestIdentifier
        self.snapshot = snapshot
    }

    public required init?(coder: NSCoder) {
        guard let identifier = coder.decodeObject(
                of: NSUUID.self,
                forKey: "requestIdentifier"
              ) as UUID?,
              let rawState = coder.decodeObject(of: NSString.self, forKey: "state") as String?,
              let state = BrewMDMDaemonStatusState(rawValue: rawState)
        else {
            return nil
        }
        let decoded: BrewMDMDaemonStatusSnapshot
        if state == .awaitingApproval {
            guard let uri = coder.decodeObject(
                    of: NSString.self,
                    forKey: "verificationURI"
                  ) as String?,
                  let code = coder.decodeObject(
                    of: NSString.self,
                    forKey: "locatorCode"
                  ) as String?,
                  let expiry = coder.decodeObject(of: NSNumber.self, forKey: "expiresAt")
            else {
                return nil
            }
            guard let snapshot = try? BrewMDMDaemonStatusSnapshot.awaitingApproval(
                verificationURI: uri,
                locatorCode: code,
                expiresAt: expiry.uint64Value,
                locatorRotated: coder.decodeBool(forKey: "locatorRotated")
            ) else {
                return nil
            }
            decoded = snapshot
        } else {
            guard !coder.containsValue(forKey: "verificationURI"),
                  !coder.containsValue(forKey: "locatorCode"),
                  !coder.containsValue(forKey: "expiresAt"),
                  !coder.decodeBool(forKey: "locatorRotated")
            else {
                return nil
            }
            decoded = BrewMDMDaemonStatusSnapshot(state: state)
        }
        requestIdentifier = identifier
        snapshot = decoded
    }

    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
        coder.encode(snapshot.state.rawValue as NSString, forKey: "state")
        if snapshot.state == .awaitingApproval {
            coder.encode(snapshot.verificationURI as NSString?, forKey: "verificationURI")
            coder.encode(snapshot.locatorCode as NSString?, forKey: "locatorCode")
            coder.encode(snapshot.expiresAt.map(NSNumber.init(value:)), forKey: "expiresAt")
            coder.encode(snapshot.locatorRotated, forKey: "locatorRotated")
        }
    }

    public var reply: BrewMDMDaemonStatusReply {
        BrewMDMDaemonStatusReply(
            requestIdentifier: requestIdentifier,
            snapshot: snapshot
        )
    }
}

public final class BrewMDMDaemonStatusService: NSObject, BrewMDMDaemonStatusXPCProtocol,
    @unchecked Sendable
{
    private let provider: any BrewMDMDaemonStatusProviding

    public init(provider: any BrewMDMDaemonStatusProviding) {
        self.provider = provider
    }

    public func status(
        _ request: BrewMDMDaemonStatusXPCRequest,
        reply: @escaping (BrewMDMDaemonStatusXPCReply) -> Void
    ) {
        reply(BrewMDMDaemonStatusXPCReply(
            requestIdentifier: request.requestIdentifier,
            snapshot: provider.daemonStatus()
        ))
    }
}
