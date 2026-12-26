import BrewMDMProtocol
import CryptoKit
import BrewMDMBuild
import Darwin
import Foundation
import Security
import Synchronization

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

public struct BrewMDMCodeSigningIdentitySet: Equatable, Sendable {
    public let teamIdentifier: String
    public let bundleIdentifiers: [String]
    public let designatedRequirement: String

    public init(teamIdentifier: String, bundleIdentifiers: [String]) throws {
        guard !bundleIdentifiers.isEmpty,
              Set(bundleIdentifiers).count == bundleIdentifiers.count
        else {
            throw BrewMDMRootHelperConfigurationError.invalidBundleIdentifier
        }
        let identities = try bundleIdentifiers.map {
            try BrewMDMCodeSigningIdentity(
                teamIdentifier: teamIdentifier,
                bundleIdentifier: $0
            )
        }
        let identifierClause = identities
            .map { "identifier \"\($0.bundleIdentifier)\"" }
            .joined(separator: " or ")
        let designatedRequirement =
            "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\" and (\(identifierClause))"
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
        self.bundleIdentifiers = bundleIdentifiers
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

final class BrewMDMRootHelperSingleResolution: Sendable {
    private let resolved = Mutex(false)

    func claim() -> Bool {
        resolved.withLock {
            guard !$0 else { return false }
            $0 = true
            return true
        }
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

public enum BrewMDMRootHelperDeviceIdentityContract {
    private static let identifierPrefix = BrewMDMAgentBuild.variant.productIdentifierPrefix
    public static let machServiceName = "\(identifierPrefix).root-helper.device-identity"
    public static let custodyIdentifier = "system-keychain-root-helper/v1"
    public static let containmentBundleIdentifier = "\(identifierPrefix).containment"

    public static func messageIsValid(_ message: Data) -> Bool {
        !message.isEmpty
            && message.count <= DeviceAuthenticationV2Limits.unsignedRequestBodyBytes
    }
}

public enum BrewMDMRootHelperDeviceIdentityOperation: String, Codable, Equatable, Sendable {
    case identity
    case sign
}

/// Installer and daemon custody must agree independently of the service home.
package enum BrewMDMPreauthorisedCustodyLayout {
    package static let directory = "/private/var/db/brewmdm-preauthorisation"
    // The daemon group needs to create and remove its own records. The sticky
    // bit stops it from unlinking or renaming records that root owns.
    package static let mode: mode_t = 0o1770
    package static let capabilityName = "pre-authorisation.v1"
    /// Records of the retired one-use flow. The installer deletes them and nothing reads them.
    package static let retiredNames: Set<String> = [
        "enrolment-transition.v1",
        "preauthorised-prepare-binding.v1",
        "preauthorised-zero-use-terminal.v1",
        ".preauthorised-prepare-binding.v1.lock",
        "enrollment-response-trust.v1",
        ".enrollment-response-trust.v1.lock",
    ]
}

public enum BrewMDMRootHelperDeviceIdentitySigningPurpose: String, CaseIterable, Codable, Equatable, Sendable {
    case deviceAuthenticationV2 = "device-authentication-v2"
    case deviceLifecycleV1 = "device-lifecycle-v1"
    case deviceEnrollmentCommitmentV1 = "device-enrollment-commitment-v1"
    case deviceEnrollmentCommitmentV2 = "device-enrollment-commitment-v2"
    case deviceEnrollmentBindingV5 = "device-enrollment-binding-v5"
    case endpointLogBatchV1 = "endpoint-log-batch-v1"
    case versionLockApplicationReceiptV1 = "version-lock-application-receipt-v1"

    private static let legacyBindingV4Prefix =
        Data("brewmdm/enrollment-binding/v4".utf8) + Data([0, 0x42, 0x4d, 0x42, 0x04])

    /// The helper signs only well-formed messages for the exact requested purpose and, where the
    /// protocol carries them, its own custody and device key.
    package func admits(_ message: Data, publicKey: Data) -> Bool {
        let encodedPublicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKey)
        guard (try? DeviceAuthenticationProtocolV2.validateP256PublicKey(encodedPublicKey)) != nil else {
            return false
        }
        let custody = BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier
        switch self {
        case .deviceAuthenticationV2, .endpointLogBatchV1, .versionLockApplicationReceiptV1:
            return (try? LinuxSignerProtocolV1.requireAdmissible(
                purpose: rawValue, signedBytes: message, publicKey: encodedPublicKey
            )) != nil
        case .deviceEnrollmentBindingV5:
            guard (try? LinuxSignerProtocolV1.requireAdmissible(
                purpose: rawValue, signedBytes: message, publicKey: encodedPublicKey
            )) != nil,
            let binding = try? DeviceEnrollmentBindingProtocolV5.parseSignedBytes(message) else {
                return false
            }
            return binding.deviceIdentityCustody == custody
        case .deviceEnrollmentCommitmentV2:
            guard (try? LinuxSignerProtocolV1.requireAdmissible(
                purpose: rawValue, signedBytes: message, publicKey: encodedPublicKey
            )) != nil,
            let commitment = try? DeviceEnrollmentCommitmentProtocolV2.parseSignedBytes(message) else {
                return false
            }
            return commitment.deviceIdentityCustody == custody
        case .deviceLifecycleV1:
            return (try? DeviceLifecycleProtocolV1.parseSignedBytes(message)) != nil
        case .deviceEnrollmentCommitmentV1:
            return (try? DeviceEnrollmentCommitmentProtocolV1.parseSignedBytes(message)) != nil
                || message.starts(with: Self.legacyBindingV4Prefix)
        }
    }
}

public enum BrewMDMRootHelperDeviceIdentityOutcome: String, Codable, Equatable, Sendable {
    case success
    case denied
    case invalidRequest = "invalid-request"
    case custodyUnavailable = "custody-unavailable"
    case signingFailed = "signing-failed"
}

public struct BrewMDMRootHelperDeviceIdentityResult: Equatable, Sendable {
    public let custodyIdentifier: String
    public let publicKeyX963: Data

    public init(custodyIdentifier: String, publicKeyX963: Data) {
        self.custodyIdentifier = custodyIdentifier
        self.publicKeyX963 = publicKeyX963
    }
}

public struct BrewMDMRootHelperDeviceIdentitySigningResult: Equatable, Sendable {
    public let custodyIdentifier: String
    public let publicKeyX963: Data
    public let signatureP1363: Data

    public init(
        custodyIdentifier: String,
        publicKeyX963: Data,
        signatureP1363: Data
    ) {
        self.custodyIdentifier = custodyIdentifier
        self.publicKeyX963 = publicKeyX963
        self.signatureP1363 = signatureP1363
    }
}

public enum BrewMDMRootHelperDeviceIdentityClientError: Error, Equatable, Sendable {
    case connectionUnavailable
    case replyMismatch
    case invalidReply
    case denied
    case invalidRequest
    case custodyUnavailable
    case signingFailed
}

public struct BrewMDMRootHelperDeviceIdentityMachServiceName: Equatable, Sendable {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let value = try BrewMDMRootHelperMachServiceName(rawValue)
        self.rawValue = value.rawValue
    }
}

public protocol BrewMDMRootHelperDeviceIdentityRequesting: Sendable {
    func identity() async throws -> BrewMDMRootHelperDeviceIdentityResult
    func sign(
        message: Data,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose
    ) async throws -> BrewMDMRootHelperDeviceIdentitySigningResult
}

@objc public protocol BrewMDMRootHelperDeviceIdentityXPCProtocol {
    func identity(
        _ request: BrewMDMRootHelperDeviceIdentityXPCRequest,
        reply: @escaping (BrewMDMRootHelperDeviceIdentityXPCReply) -> Void
    )

    func sign(
        _ request: BrewMDMRootHelperDeviceIdentityXPCRequest,
        reply: @escaping (BrewMDMRootHelperDeviceIdentityXPCReply) -> Void
    )
}

public final class BrewMDMRootHelperDeviceIdentityXPCRequest: NSObject, NSSecureCoding,
    @unchecked Sendable
{
    public static let supportsSecureCoding = true

    public let requestIdentifier: UUID
    public let operation: BrewMDMRootHelperDeviceIdentityOperation
    public let purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose?
    public let message: Data?

    public init(requestIdentifier: UUID) {
        self.requestIdentifier = requestIdentifier
        operation = .identity
        purpose = nil
        message = nil
    }

    public init(
        requestIdentifier: UUID,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose,
        message: Data
    ) {
        self.requestIdentifier = requestIdentifier
        operation = .sign
        self.purpose = purpose
        self.message = message
    }

    public required init?(coder: NSCoder) {
        guard let identifier = coder.decodeObject(
                of: NSUUID.self,
                forKey: "requestIdentifier"
              ) as UUID?,
              let rawOperation = coder.decodeObject(
                of: NSString.self,
                forKey: "operation"
              ) as String?,
              let operation = BrewMDMRootHelperDeviceIdentityOperation(rawValue: rawOperation)
        else {
            return nil
        }
        requestIdentifier = identifier
        self.operation = operation
        switch operation {
        case .identity:
            guard !coder.containsValue(forKey: "purpose"),
                  !coder.containsValue(forKey: "message")
            else {
                return nil
            }
            purpose = nil
            message = nil
        case .sign:
            guard let rawPurpose = coder.decodeObject(
                    of: NSString.self,
                    forKey: "purpose"
                  ) as String?,
                  let purpose = BrewMDMRootHelperDeviceIdentitySigningPurpose(
                    rawValue: rawPurpose
                  ),
                  let message = coder.decodeObject(
                    of: NSData.self,
                    forKey: "message"
                  ) as Data?
            else {
                return nil
            }
            self.purpose = purpose
            self.message = message
        }
    }

    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
        coder.encode(operation.rawValue as NSString, forKey: "operation")
        if operation == .sign {
            coder.encode(purpose?.rawValue as NSString?, forKey: "purpose")
            coder.encode(message as NSData?, forKey: "message")
        }
    }
}

public final class BrewMDMRootHelperDeviceIdentityXPCReply: NSObject, NSSecureCoding,
    @unchecked Sendable
{
    public static let supportsSecureCoding = true

    public let requestIdentifier: UUID
    public let outcome: BrewMDMRootHelperDeviceIdentityOutcome
    public let custodyIdentifier: String?
    public let publicKeyX963: Data?
    public let signatureP1363: Data?

    public init(
        requestIdentifier: UUID,
        outcome: BrewMDMRootHelperDeviceIdentityOutcome,
        custodyIdentifier: String? = nil,
        publicKeyX963: Data? = nil,
        signatureP1363: Data? = nil
    ) {
        self.requestIdentifier = requestIdentifier
        self.outcome = outcome
        self.custodyIdentifier = custodyIdentifier
        self.publicKeyX963 = publicKeyX963
        self.signatureP1363 = signatureP1363
    }

    public required init?(coder: NSCoder) {
        guard let identifier = coder.decodeObject(
                of: NSUUID.self,
                forKey: "requestIdentifier"
              ) as UUID?,
              let rawOutcome = coder.decodeObject(
                of: NSString.self,
                forKey: "outcome"
              ) as String?,
              let outcome = BrewMDMRootHelperDeviceIdentityOutcome(rawValue: rawOutcome)
        else {
            return nil
        }
        requestIdentifier = identifier
        self.outcome = outcome
        custodyIdentifier = coder.decodeObject(
            of: NSString.self,
            forKey: "custodyIdentifier"
        ) as String?
        publicKeyX963 = coder.decodeObject(
            of: NSData.self,
            forKey: "publicKeyX963"
        ) as Data?
        signatureP1363 = coder.decodeObject(
            of: NSData.self,
            forKey: "signatureP1363"
        ) as Data?
    }

    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
        coder.encode(outcome.rawValue as NSString, forKey: "outcome")
        coder.encode(custodyIdentifier as NSString?, forKey: "custodyIdentifier")
        coder.encode(publicKeyX963 as NSData?, forKey: "publicKeyX963")
        coder.encode(signatureP1363 as NSData?, forKey: "signatureP1363")
    }
}

public enum BrewMDMRootHelperDeviceIdentityReplyValidator {
    public static func validateIdentity(
        _ reply: BrewMDMRootHelperDeviceIdentityXPCReply,
        for requestIdentifier: UUID
    ) throws -> BrewMDMRootHelperDeviceIdentityResult {
        try validateCorrelationAndOutcome(reply, for: requestIdentifier)
        guard reply.custodyIdentifier == BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
              let publicKey = reply.publicKeyX963,
              reply.signatureP1363 == nil,
              validPublicKey(publicKey)
        else {
            throw BrewMDMRootHelperDeviceIdentityClientError.invalidReply
        }
        return BrewMDMRootHelperDeviceIdentityResult(
            custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            publicKeyX963: publicKey
        )
    }

    public static func validateSignature(
        _ reply: BrewMDMRootHelperDeviceIdentityXPCReply,
        for requestIdentifier: UUID,
        message: Data
    ) throws -> BrewMDMRootHelperDeviceIdentitySigningResult {
        try validateCorrelationAndOutcome(reply, for: requestIdentifier)
        guard reply.custodyIdentifier == BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
              let publicKey = reply.publicKeyX963,
              let signature = reply.signatureP1363,
              validPublicKey(publicKey),
              signature.count == DeviceAuthenticationV2Limits.signatureBytes,
              let key = try? P256.Signing.PublicKey(x963Representation: publicKey),
              let value = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              key.isValidSignature(value, for: message)
        else {
            throw BrewMDMRootHelperDeviceIdentityClientError.invalidReply
        }
        return BrewMDMRootHelperDeviceIdentitySigningResult(
            custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            publicKeyX963: publicKey,
            signatureP1363: signature
        )
    }

    private static func validateCorrelationAndOutcome(
        _ reply: BrewMDMRootHelperDeviceIdentityXPCReply,
        for requestIdentifier: UUID
    ) throws {
        guard reply.requestIdentifier == requestIdentifier else {
            throw BrewMDMRootHelperDeviceIdentityClientError.replyMismatch
        }
        guard reply.outcome == .success else {
            guard reply.custodyIdentifier == nil,
                  reply.publicKeyX963 == nil,
                  reply.signatureP1363 == nil
            else {
                throw BrewMDMRootHelperDeviceIdentityClientError.invalidReply
            }
            switch reply.outcome {
            case .success:
                preconditionFailure("handled by guard")
            case .denied:
                throw BrewMDMRootHelperDeviceIdentityClientError.denied
            case .invalidRequest:
                throw BrewMDMRootHelperDeviceIdentityClientError.invalidRequest
            case .custodyUnavailable:
                throw BrewMDMRootHelperDeviceIdentityClientError.custodyUnavailable
            case .signingFailed:
                throw BrewMDMRootHelperDeviceIdentityClientError.signingFailed
            }
        }
    }

    private static func validPublicKey(_ publicKey: Data) -> Bool {
        publicKey.count == DeviceAuthenticationV2Limits.publicKeyBytes
            && publicKey.first == 0x04
            && (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil
    }
}
