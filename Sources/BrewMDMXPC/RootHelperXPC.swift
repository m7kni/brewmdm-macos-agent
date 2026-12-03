import BrewMDMProtocol
import CryptoKit
import BrewMDMBuild
import Darwin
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
    case prepareSign = "prepare-sign"
    case prepareVerify = "prepare-verify"
    case prepareRelease = "prepare-release"
}

/// Installer and daemon/helper custody must agree independently of the service home.
package enum BrewMDMPreauthorisedCustodyLayout {
    package static let directory = "/private/var/db/brewmdm-preauthorisation"
    // The daemon group needs to create and remove its own records. The sticky
    // bit stops it from unlinking or renaming root-owned helper records.
    package static let mode: mode_t = 0o1770
    package static let capabilityName = "pre-authorisation.v1"
    package static let transitionName = "enrolment-transition.v1"
    package static let prepareBindingName = "preauthorised-prepare-binding.v1"
    package static let zeroUseTerminalName = "preauthorised-zero-use-terminal.v1"
    package static let prepareLockName = ".preauthorised-prepare-binding.v1.lock"
    package static let responseTrustName = "enrollment-response-trust.v1"
    package static let responseTrustLockName = ".enrollment-response-trust.v1.lock"
}

public enum BrewMDMPreauthorisedPrepareMode: String, Codable, Equatable, Sendable {
    case first
    case recover
    case reconcile
}

public struct BrewMDMPreauthorisedPrepareRequest: Equatable, Sendable {
    public let mode: BrewMDMPreauthorisedPrepareMode
    public let instanceId: String
    public let authorizationId: String
    public let endpointUpdateVariant: String
    public let proposedDeviceName: String
    public let requestNonce: Data
    public let capability: Data?

    public init(
        mode: BrewMDMPreauthorisedPrepareMode,
        instanceId: String,
        authorizationId: String,
        endpointUpdateVariant: String,
        proposedDeviceName: String,
        requestNonce: Data,
        capability: Data?
    ) throws {
        guard UUID(uuidString: instanceId)?.uuidString.lowercased() == instanceId,
              UUID(uuidString: authorizationId)?.uuidString.lowercased() == authorizationId,
              ["test", "production"].contains(endpointUpdateVariant),
              !proposedDeviceName.isEmpty,
              proposedDeviceName.utf8.count <= DeviceAuthenticationV2Limits.deviceNameUtf8Bytes,
              proposedDeviceName.unicodeScalars.allSatisfy({
                $0.value > 0x1f && !(0x7f...0x9f).contains($0.value)
              }),
              requestNonce.count == DeviceAuthenticationV2Limits.credentialBytes,
              (mode == .first && capability?.count == DeviceAuthenticationV2Limits.credentialBytes)
                || (mode != .first && capability == nil)
        else {
            throw BrewMDMRootHelperDeviceIdentityClientError.invalidRequest
        }
        self.mode = mode
        self.instanceId = instanceId
        self.authorizationId = authorizationId
        self.endpointUpdateVariant = endpointUpdateVariant
        self.proposedDeviceName = proposedDeviceName
        self.requestNonce = requestNonce
        self.capability = capability
    }
}

public enum BrewMDMRootHelperDeviceIdentitySigningPurpose: String, Codable, Equatable, Sendable {
    case deviceAuthenticationV2 = "device-authentication-v2"
    case deviceLifecycleV1 = "device-lifecycle-v1"
    case deviceEnrollmentCommitmentV1 = "device-enrollment-commitment-v1"
    case endpointLogBatchV1 = "endpoint-log-batch-v1"
    case versionLockApplicationReceiptV1 = "version-lock-application-receipt-v1"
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

public struct BrewMDMPreauthorisedPrepareSigningResult: Equatable, Sendable {
    public let custodyIdentifier: String
    public let publicKeyX963: Data
    public let signedFrames: Data
    public let signatureP1363: Data
    public let declaredEpochs: [UInt64]
    public let prepareAttemptNonce: Data

    public init(
        custodyIdentifier: String,
        publicKeyX963: Data,
        signedFrames: Data,
        signatureP1363: Data,
        declaredEpochs: [UInt64],
        prepareAttemptNonce: Data
    ) {
        self.custodyIdentifier = custodyIdentifier
        self.publicKeyX963 = publicKeyX963
        self.signedFrames = signedFrames
        self.signatureP1363 = signatureP1363
        self.declaredEpochs = declaredEpochs
        self.prepareAttemptNonce = prepareAttemptNonce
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
    func prepareSign(
        _ request: BrewMDMPreauthorisedPrepareRequest
    ) async throws -> BrewMDMPreauthorisedPrepareSigningResult
    func verifyPrepareResponse(_ response: Data) async throws -> Data
    func releasePrepareBindingAfterTerminal() async throws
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

    func prepareSign(
        _ request: BrewMDMRootHelperDeviceIdentityXPCRequest,
        reply: @escaping (BrewMDMRootHelperDeviceIdentityXPCReply) -> Void
    )

    func verifyPrepareResponse(
        _ request: BrewMDMRootHelperDeviceIdentityXPCRequest,
        reply: @escaping (BrewMDMRootHelperDeviceIdentityXPCReply) -> Void
    )

    func releasePrepareBindingAfterTerminal(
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
    public let prepareRequest: BrewMDMPreauthorisedPrepareRequest?
    public let prepareResponse: Data?

    public init(requestIdentifier: UUID) {
        self.requestIdentifier = requestIdentifier
        operation = .identity
        purpose = nil
        message = nil
        prepareRequest = nil
        prepareResponse = nil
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
        prepareRequest = nil
        prepareResponse = nil
    }

    public init(
        requestIdentifier: UUID,
        prepareRequest: BrewMDMPreauthorisedPrepareRequest
    ) {
        self.requestIdentifier = requestIdentifier
        operation = .prepareSign
        purpose = nil
        message = nil
        self.prepareRequest = prepareRequest
        prepareResponse = nil
    }

    public init(requestIdentifier: UUID, prepareResponse: Data) {
        self.requestIdentifier = requestIdentifier
        operation = .prepareVerify
        purpose = nil
        message = nil
        prepareRequest = nil
        self.prepareResponse = prepareResponse
    }

    public init(releasePrepareBindingAfterTerminal requestIdentifier: UUID) {
        self.requestIdentifier = requestIdentifier
        operation = .prepareRelease
        purpose = nil
        message = nil
        prepareRequest = nil
        prepareResponse = nil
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
            prepareRequest = nil
            prepareResponse = nil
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
            prepareRequest = nil
            prepareResponse = nil
        case .prepareSign:
            guard !coder.containsValue(forKey: "purpose"),
                  !coder.containsValue(forKey: "message"),
                  let rawMode = coder.decodeObject(of: NSString.self, forKey: "prepare.mode") as String?,
                  let mode = BrewMDMPreauthorisedPrepareMode(rawValue: rawMode),
                  let instanceId = coder.decodeObject(of: NSString.self, forKey: "prepare.instanceId") as String?,
                  let authorizationId = coder.decodeObject(of: NSString.self, forKey: "prepare.authorizationId") as String?,
                  let variant = coder.decodeObject(of: NSString.self, forKey: "prepare.variant") as String?,
                  let deviceName = coder.decodeObject(of: NSString.self, forKey: "prepare.deviceName") as String?,
                  let requestNonce = coder.decodeObject(of: NSData.self, forKey: "prepare.requestNonce") as Data?
            else { return nil }
            let capability = coder.decodeObject(of: NSData.self, forKey: "prepare.capability") as Data?
            guard let value = try? BrewMDMPreauthorisedPrepareRequest(
                mode: mode,
                instanceId: instanceId,
                authorizationId: authorizationId,
                endpointUpdateVariant: variant,
                proposedDeviceName: deviceName,
                requestNonce: requestNonce,
                capability: capability
            ) else { return nil }
            purpose = nil
            message = nil
            prepareRequest = value
            prepareResponse = nil
        case .prepareVerify:
            guard !coder.containsValue(forKey: "purpose"),
                  !coder.containsValue(forKey: "message"),
                  let response = coder.decodeObject(
                    of: NSData.self,
                    forKey: "prepare.response"
                  ) as Data?,
                  !response.isEmpty,
                  response.count <= DeviceAuthenticationV2Limits.enrollmentIngressBytes
            else { return nil }
            purpose = nil
            message = nil
            prepareRequest = nil
            prepareResponse = response
        case .prepareRelease:
            guard !coder.containsValue(forKey: "purpose"),
                  !coder.containsValue(forKey: "message"),
                  !coder.containsValue(forKey: "prepare.response")
            else { return nil }
            purpose = nil
            message = nil
            prepareRequest = nil
            prepareResponse = nil
        }
    }

    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
        coder.encode(operation.rawValue as NSString, forKey: "operation")
        if operation == .sign {
            coder.encode(purpose?.rawValue as NSString?, forKey: "purpose")
            coder.encode(message as NSData?, forKey: "message")
        } else if let prepareRequest {
            coder.encode(prepareRequest.mode.rawValue as NSString, forKey: "prepare.mode")
            coder.encode(prepareRequest.instanceId as NSString, forKey: "prepare.instanceId")
            coder.encode(prepareRequest.authorizationId as NSString, forKey: "prepare.authorizationId")
            coder.encode(prepareRequest.endpointUpdateVariant as NSString, forKey: "prepare.variant")
            coder.encode(prepareRequest.proposedDeviceName as NSString, forKey: "prepare.deviceName")
            coder.encode(prepareRequest.requestNonce as NSData, forKey: "prepare.requestNonce")
            coder.encode(prepareRequest.capability as NSData?, forKey: "prepare.capability")
        } else if let prepareResponse {
            coder.encode(prepareResponse as NSData, forKey: "prepare.response")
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
    public let signedFrames: Data?
    public let declaredEpochs: [UInt64]?
    public let prepareAttemptNonce: Data?
    public let verifiedPrepareResponse: Data?

    public init(
        requestIdentifier: UUID,
        outcome: BrewMDMRootHelperDeviceIdentityOutcome,
        custodyIdentifier: String? = nil,
        publicKeyX963: Data? = nil,
        signatureP1363: Data? = nil,
        signedFrames: Data? = nil,
        declaredEpochs: [UInt64]? = nil,
        prepareAttemptNonce: Data? = nil,
        verifiedPrepareResponse: Data? = nil
    ) {
        self.requestIdentifier = requestIdentifier
        self.outcome = outcome
        self.custodyIdentifier = custodyIdentifier
        self.publicKeyX963 = publicKeyX963
        self.signatureP1363 = signatureP1363
        self.signedFrames = signedFrames
        self.declaredEpochs = declaredEpochs
        self.prepareAttemptNonce = prepareAttemptNonce
        self.verifiedPrepareResponse = verifiedPrepareResponse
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
        signedFrames = coder.decodeObject(of: NSData.self, forKey: "signedFrames") as Data?
        let epochObjects = coder.decodeObject(
            of: [NSArray.self, NSNumber.self],
            forKey: "declaredEpochs"
        ) as? [NSNumber]
        declaredEpochs = epochObjects?.map(\.uint64Value)
        prepareAttemptNonce = coder.decodeObject(
            of: NSData.self,
            forKey: "prepareAttemptNonce"
        ) as Data?
        verifiedPrepareResponse = coder.decodeObject(
            of: NSData.self,
            forKey: "verifiedPrepareResponse"
        ) as Data?
    }

    public func encode(with coder: NSCoder) {
        coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
        coder.encode(outcome.rawValue as NSString, forKey: "outcome")
        coder.encode(custodyIdentifier as NSString?, forKey: "custodyIdentifier")
        coder.encode(publicKeyX963 as NSData?, forKey: "publicKeyX963")
        coder.encode(signatureP1363 as NSData?, forKey: "signatureP1363")
        coder.encode(signedFrames as NSData?, forKey: "signedFrames")
        coder.encode(declaredEpochs?.map(NSNumber.init(value:)) as NSArray?, forKey: "declaredEpochs")
        coder.encode(prepareAttemptNonce as NSData?, forKey: "prepareAttemptNonce")
        coder.encode(verifiedPrepareResponse as NSData?, forKey: "verifiedPrepareResponse")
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
              reply.signedFrames == nil,
              reply.declaredEpochs == nil,
              reply.prepareAttemptNonce == nil,
              reply.verifiedPrepareResponse == nil,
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
              reply.signedFrames == nil,
              reply.declaredEpochs == nil,
              reply.prepareAttemptNonce == nil,
              reply.verifiedPrepareResponse == nil,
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

    public static func validatePrepareSignature(
        _ reply: BrewMDMRootHelperDeviceIdentityXPCReply,
        for requestIdentifier: UUID,
        request: BrewMDMPreauthorisedPrepareRequest
    ) throws -> BrewMDMPreauthorisedPrepareSigningResult {
        try validateCorrelationAndOutcome(reply, for: requestIdentifier)
        guard reply.custodyIdentifier == BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
              let publicKey = reply.publicKeyX963,
              let signature = reply.signatureP1363,
              let signedFrames = reply.signedFrames,
              let declaredEpochs = reply.declaredEpochs,
              let prepareAttemptNonce = reply.prepareAttemptNonce,
              reply.verifiedPrepareResponse == nil,
              validPublicKey(publicKey),
              signature.count == DeviceAuthenticationV2Limits.signatureBytes,
              (try? DeviceAuthenticationProtocolV2.validateP1363Signature(
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(signature)
              )) == signature,
              prepareAttemptNonce.count == DeviceAuthenticationV2Limits.credentialBytes,
              !declaredEpochs.isEmpty,
              zip(declaredEpochs, declaredEpochs.dropFirst()).allSatisfy({ $0.0 > $0.1 }),
              let key = try? P256.Signing.PublicKey(x963Representation: publicKey),
              let value = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              key.isValidSignature(value, for: signedFrames),
              let parsed = try? PreauthorisedEnrollmentProtocolV2.parseRequestSignedBytes(signedFrames),
              parsed["instanceId"] as? String == request.instanceId,
              parsed["authorizationId"] as? String == request.authorizationId,
              parsed["endpointUpdateVariant"] as? String == request.endpointUpdateVariant,
              parsed["proposedDeviceName"] as? String == request.proposedDeviceName,
              (request.mode == .reconcile
                ? parsed["prepareMode"] == nil
                : parsed["prepareMode"] as? String == request.mode.rawValue),
              parsed["requestNonce"] as? String
                == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(request.requestNonce),
              parsed["prepareAttemptNonce"] as? String
                == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(prepareAttemptNonce),
              parsed["publicKey"] as? String
                == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKey),
              (parsed["trustedResponseSigningEpochs"] as? [NSNumber])?.map(\.uint64Value)
                == declaredEpochs
        else {
            throw BrewMDMRootHelperDeviceIdentityClientError.invalidReply
        }
        let parsedCapability = parsed["preAuthorization"] as? String
        let expectedCapability = request.capability.map(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL
        )
        guard parsedCapability == expectedCapability else {
            throw BrewMDMRootHelperDeviceIdentityClientError.invalidReply
        }
        return BrewMDMPreauthorisedPrepareSigningResult(
            custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            publicKeyX963: publicKey,
            signedFrames: signedFrames,
            signatureP1363: signature,
            declaredEpochs: declaredEpochs,
            prepareAttemptNonce: prepareAttemptNonce
        )
    }

    public static func validatePrepareResponse(
        _ reply: BrewMDMRootHelperDeviceIdentityXPCReply,
        for requestIdentifier: UUID,
        response: Data
    ) throws -> Data {
        try validateCorrelationAndOutcome(reply, for: requestIdentifier)
        guard reply.custodyIdentifier == nil,
              reply.publicKeyX963 == nil,
              reply.signatureP1363 == nil,
              reply.signedFrames == nil,
              reply.declaredEpochs == nil,
              reply.prepareAttemptNonce == nil,
              reply.verifiedPrepareResponse == response
        else {
            throw BrewMDMRootHelperDeviceIdentityClientError.invalidReply
        }
        return response
    }

    public static func validatePrepareRelease(
        _ reply: BrewMDMRootHelperDeviceIdentityXPCReply,
        for requestIdentifier: UUID
    ) throws {
        try validateCorrelationAndOutcome(reply, for: requestIdentifier)
        guard reply.custodyIdentifier == nil,
              reply.publicKeyX963 == nil,
              reply.signatureP1363 == nil,
              reply.signedFrames == nil,
              reply.declaredEpochs == nil,
              reply.prepareAttemptNonce == nil,
              reply.verifiedPrepareResponse == nil
        else { throw BrewMDMRootHelperDeviceIdentityClientError.invalidReply }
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
                  reply.signatureP1363 == nil,
                  reply.signedFrames == nil,
                  reply.declaredEpochs == nil,
                  reply.prepareAttemptNonce == nil,
                  reply.verifiedPrepareResponse == nil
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
