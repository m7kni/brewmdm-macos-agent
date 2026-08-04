import Foundation
import Security

public enum BrewMDMRootHelperOperation: String, Codable, Equatable, Sendable {
    case status
}

public enum BrewMDMRootHelperOutcome: String, Codable, Equatable, Sendable {
    case available
    case denied
}

public struct BrewMDMRootHelperRequest: Codable, Equatable, Sendable {
    public let requestIdentifier: UUID
    public let operation: BrewMDMRootHelperOperation

    public init(requestIdentifier: UUID) {
        self.requestIdentifier = requestIdentifier
        operation = .status
    }
}

public struct BrewMDMRootHelperReply: Codable, Equatable, Sendable {
    public let requestIdentifier: UUID
    public let outcome: BrewMDMRootHelperOutcome

    public init(requestIdentifier: UUID, outcome: BrewMDMRootHelperOutcome) {
        self.requestIdentifier = requestIdentifier
        self.outcome = outcome
    }
}

public enum BrewMDMRootHelperClientError: Error, Equatable, Sendable {
    case connectionUnavailable
    case replyMismatch
    case denied
}

public enum BrewMDMRootHelperReplyValidator {
    public static func validate(
        _ reply: BrewMDMRootHelperReply,
        for requestIdentifier: UUID
    ) throws -> BrewMDMRootHelperOutcome {
        guard reply.requestIdentifier == requestIdentifier else {
            throw BrewMDMRootHelperClientError.replyMismatch
        }
        guard reply.outcome == .available else {
            throw BrewMDMRootHelperClientError.denied
        }
        return reply.outcome
    }
}

public enum BrewMDMRootHelperConfigurationError: Error, Equatable, Sendable {
    case invalidTeamIdentifier
    case invalidBundleIdentifier
    case invalidMachServiceName
}

public struct BrewMDMCodeSigningIdentity: Equatable, Sendable {
    public let teamIdentifier: String
    public let bundleIdentifier: String
    public let designatedRequirement: String

    public init(teamIdentifier: String, bundleIdentifier: String) throws {
        let teamCharacters = CharacterSet.uppercaseLetters.union(.decimalDigits)
        guard !teamIdentifier.isEmpty,
              teamIdentifier.unicodeScalars.allSatisfy(teamCharacters.contains)
        else {
            throw BrewMDMRootHelperConfigurationError.invalidTeamIdentifier
        }
        let bundleCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        guard !bundleIdentifier.isEmpty,
              bundleIdentifier.contains("."),
              bundleIdentifier.unicodeScalars.allSatisfy(bundleCharacters.contains)
        else {
            throw BrewMDMRootHelperConfigurationError.invalidBundleIdentifier
        }
        let designatedRequirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\" and identifier \"\(bundleIdentifier)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(
            designatedRequirement as CFString,
            SecCSFlags(),
            &requirement
        ) == errSecSuccess
        else {
            throw BrewMDMRootHelperConfigurationError.invalidBundleIdentifier
        }
        self.teamIdentifier = teamIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.designatedRequirement = designatedRequirement
    }
}

public struct BrewMDMRootHelperMachServiceName: Equatable, Sendable {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        guard !rawValue.isEmpty,
              rawValue.unicodeScalars.allSatisfy(allowed.contains)
        else {
            throw BrewMDMRootHelperConfigurationError.invalidMachServiceName
        }
        self.rawValue = rawValue
    }
}

public struct BrewMDMTrustedPeerIdentity: Equatable, Sendable {
    public let effectiveUserIdentifier: uid_t
    public let effectiveGroupIdentifier: gid_t
    public let processIdentifier: pid_t
    public let auditSessionIdentifier: Int32

    public init(
        effectiveUserIdentifier: uid_t,
        effectiveGroupIdentifier: gid_t,
        processIdentifier: pid_t,
        auditSessionIdentifier: Int32
    ) {
        self.effectiveUserIdentifier = effectiveUserIdentifier
        self.effectiveGroupIdentifier = effectiveGroupIdentifier
        self.processIdentifier = processIdentifier
        self.auditSessionIdentifier = auditSessionIdentifier
    }
}

public protocol BrewMDMRootHelperStatusRequesting: Sendable {
    func status() async throws -> BrewMDMRootHelperOutcome
}

final class BrewMDMRootHelperSingleResolution: @unchecked Sendable {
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

@objc public protocol BrewMDMRootHelperXPCProtocol {
    func status(
        _ request: BrewMDMRootHelperXPCRequest,
        reply: @escaping (BrewMDMRootHelperXPCReply) -> Void
    )
}

public final class BrewMDMRootHelperXPCRequest: NSObject, NSSecureCoding {
    public static let supportsSecureCoding = true

    public let requestIdentifier: UUID

    public init(requestIdentifier: UUID) {
        self.requestIdentifier = requestIdentifier
    }

    public required init?(coder: NSCoder) {
        guard let identifier = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID? else {
            return nil
        }
        requestIdentifier = identifier
    }

    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    }
}

public final class BrewMDMRootHelperXPCReply: NSObject, NSSecureCoding {
    public static let supportsSecureCoding = true

    public let requestIdentifier: UUID
    public let outcome: BrewMDMRootHelperOutcome

    public init(requestIdentifier: UUID, outcome: BrewMDMRootHelperOutcome) {
        self.requestIdentifier = requestIdentifier
        self.outcome = outcome
    }

    public required init?(coder: NSCoder) {
        guard let identifier = coder.decodeObject(of: NSUUID.self, forKey: "requestIdentifier") as UUID?,
              let rawOutcome = coder.decodeObject(of: NSString.self, forKey: "outcome") as String?,
              let outcome = BrewMDMRootHelperOutcome(rawValue: rawOutcome)
        else {
            return nil
        }
        requestIdentifier = identifier
        self.outcome = outcome
    }

    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
        coder.encode(outcome.rawValue as NSString, forKey: "outcome")
    }

    public var reply: BrewMDMRootHelperReply {
        BrewMDMRootHelperReply(requestIdentifier: requestIdentifier, outcome: outcome)
    }
}
