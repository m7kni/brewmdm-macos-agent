import BrewMDMBuild
import BrewMDMEnrollmentTransport
import BrewMDMProtocol
import CoreFoundation
import Darwin
import Foundation

package struct BrewMDMEnrollmentConfiguration: Equatable, Sendable {
    package let origin: EnrollmentOrigin
    /// The browser origin that approves an interactive claim. Absent means the API
    /// origin. It is never part of the enrollment binding, trust context or bootstrap.
    package let approvalOrigin: EnrollmentApprovalOrigin?
    package let proposedDeviceName: String
    package let proposedPlacement: String?
    package let instanceId: String?
    package let authorizationId: String?
    package enum TokenSource: String, Sendable { case profile, file }
    package let enrollmentTokenSource: TokenSource?

    package init(
        origin: EnrollmentOrigin,
        approvalOrigin: EnrollmentApprovalOrigin? = nil,
        proposedDeviceName: String,
        proposedPlacement: String?,
        instanceId: String? = nil,
        authorizationId: String? = nil,
        enrollmentTokenSource: TokenSource? = nil
    ) {
        self.origin = origin
        self.approvalOrigin = approvalOrigin
        self.proposedDeviceName = proposedDeviceName
        self.proposedPlacement = proposedPlacement
        self.instanceId = instanceId
        self.authorizationId = authorizationId
        self.enrollmentTokenSource = enrollmentTokenSource
    }
}

package enum BrewMDMEnrollmentConfigurationError: Error, Equatable, Sendable {
    case unsafeRecord
    case invalid
}

package protocol BrewMDMEnrollmentConfigurationReading: Sendable {
    func read() throws -> BrewMDMEnrollmentConfiguration
}

package struct DarwinBrewMDMEnrollmentConfigurationReader: BrewMDMEnrollmentConfigurationReading {
    private static let productionPath = "/private/etc/brewmdm/enrollment.v1.json"

    private let path: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let expectedMode: mode_t

    package init() {
        path = Self.productionPath
        expectedOwnerID = 0
        expectedGroupID = 0
        expectedMode = S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH
    }

    package init(
        testPath: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        expectedMode: mode_t
    ) {
        path = testPath
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.expectedMode = expectedMode
    }

    package func read() throws -> BrewMDMEnrollmentConfiguration {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else {
            throw BrewMDMEnrollmentConfigurationError.unsafeRecord
        }
        defer { _ = close(descriptor) }

        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == expectedMode,
              status.st_size > 0,
              status.st_size <= DeviceAuthenticationV2Limits.enrollmentIngressBytes
        else {
            throw BrewMDMEnrollmentConfigurationError.unsafeRecord
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: DeviceAuthenticationV2Limits.enrollmentIngressBytes)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else {
                throw BrewMDMEnrollmentConfigurationError.unsafeRecord
            }
            if count == 0 { break }
            guard data.count <= DeviceAuthenticationV2Limits.enrollmentIngressBytes - count else {
                throw BrewMDMEnrollmentConfigurationError.unsafeRecord
            }
            data.append(buffer, count: count)
        }
        return try Self.decode(data)
    }

    private static func decode(_ data: Data) throws -> BrewMDMEnrollmentConfiguration {
        do {
            let fields = try StrictFlatConfigurationJSON.decode(data)
            let interactiveKeys: Set<String> = [
                "origin", "proposedDeviceName", "proposedPlacement",
            ]
            let preauthorisedKeys = interactiveKeys.union(["instanceId", "authorizationId"])
            // Optional in both forms: a preauthorised claim carries no verification
            // URI, but its fallback is an interactive claim, which does.
            let keys = Set(fields.keys).subtracting(["approvalOrigin"])
            let tokenSource: BrewMDMEnrollmentConfiguration.TokenSource?
            if keys == interactiveKeys.union(["enrollmentTokenSource"]) {
                guard case let .string(source)? = fields["enrollmentTokenSource"],
                      let parsed = BrewMDMEnrollmentConfiguration.TokenSource(rawValue: source)
                else { throw BrewMDMEnrollmentConfigurationError.invalid }
                tokenSource = parsed
            } else {
                tokenSource = nil
            }
            guard keys == interactiveKeys || keys == preauthorisedKeys || tokenSource != nil,
                  case let .string(originText)? = fields["origin"],
                  case let .string(proposedDeviceName)? = fields["proposedDeviceName"],
                  let originURL = URL(string: originText),
                  originURL.absoluteString == originText,
                  Self.isHumanText(
                    proposedDeviceName,
                    maximumBytes: DeviceAuthenticationV2Limits.deviceNameUtf8Bytes
                  )
            else {
                throw BrewMDMEnrollmentConfigurationError.invalid
            }

            let approvalOrigin: EnrollmentApprovalOrigin?
            switch fields["approvalOrigin"] {
            case nil:
                approvalOrigin = nil
            case let .string(value):
                approvalOrigin = try EnrollmentApprovalOrigin(value)
            case .null:
                throw BrewMDMEnrollmentConfigurationError.invalid
            }

            let proposedPlacement: String?
            switch fields["proposedPlacement"] {
            case .null:
                proposedPlacement = nil
            case let .string(value):
                guard Self.isHumanText(
                    value,
                    maximumBytes: DeviceAuthenticationV2Limits.placementUtf8Bytes
                ) else {
                    throw BrewMDMEnrollmentConfigurationError.invalid
                }
                proposedPlacement = value
            case nil:
                throw BrewMDMEnrollmentConfigurationError.invalid
            }

            let instanceId: String?
            let authorizationId: String?
            if keys == preauthorisedKeys {
                guard case let .string(instance)? = fields["instanceId"],
                      case let .string(authorization)? = fields["authorizationId"],
                      EnrollmentTransportCanonicalUUID.validate(instance),
                      EnrollmentTransportCanonicalUUID.validate(authorization)
                else {
                    throw BrewMDMEnrollmentConfigurationError.invalid
                }
                instanceId = instance
                authorizationId = authorization
            } else {
                instanceId = nil
                authorizationId = nil
            }

            return try BrewMDMEnrollmentConfiguration(
                origin: EnrollmentOrigin(originURL),
                approvalOrigin: approvalOrigin,
                proposedDeviceName: proposedDeviceName,
                proposedPlacement: proposedPlacement,
                instanceId: instanceId,
                authorizationId: authorizationId,
                enrollmentTokenSource: tokenSource
            )
        } catch let error as BrewMDMEnrollmentConfigurationError {
            throw error
        } catch {
            throw BrewMDMEnrollmentConfigurationError.invalid
        }
    }

    private static func isHumanText(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maximumBytes
            && value.unicodeScalars.allSatisfy {
                $0.value > 0x1f && !(0x7f...0x9f).contains($0.value)
            }
    }
}

/// Read a single forced dictionary so the origin and token come from the same
/// profile. Neither a local default nor a profile can choose the API origin.
package enum ManagedEnrollmentPreference {
    static func read(origin: String) -> Data? {
        let domain = "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).daemon" as CFString
        let key = "ManagedEnrollment" as CFString
        guard CFPreferencesAppValueIsForced(key, domain) else { return nil }
        let value = CFPreferencesCopyAppValue(key, domain) as? [String: String]
        return decode(value, forced: CFPreferencesAppValueIsForced(key, domain), origin: origin)
    }

    static func decode(_ value: [String: String]?, forced: Bool, origin: String) -> Data? {
        guard forced, let value, value.count == 2,
              value["origin"] == origin, let token = value["token"]
        else { return nil }
        return try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            token, expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
        )
    }
}

private enum ConfigurationJSONValue: Equatable {
    case string(String)
    case null
}

private struct StrictFlatConfigurationJSON {
    private let bytes: [UInt8]
    private var index = 0

    static func decode(_ data: Data) throws -> [String: ConfigurationJSONValue] {
        guard !data.starts(with: [0xef, 0xbb, 0xbf]) else {
            throw BrewMDMEnrollmentConfigurationError.invalid
        }
        var parser = Self(bytes: Array(data))
        let result = try parser.object()
        parser.whitespace()
        guard parser.index == parser.bytes.count else {
            throw BrewMDMEnrollmentConfigurationError.invalid
        }
        return result
    }

    private mutating func object() throws -> [String: ConfigurationJSONValue] {
        whitespace()
        try consume(0x7b)
        whitespace()
        var result: [String: ConfigurationJSONValue] = [:]
        if take(0x7d) { return result }
        while true {
            let key = try string()
            guard result[key] == nil else {
                throw BrewMDMEnrollmentConfigurationError.invalid
            }
            whitespace()
            try consume(0x3a)
            whitespace()
            let value: ConfigurationJSONValue
            if peek() == 0x22 {
                value = .string(try string())
            } else {
                try literal([0x6e, 0x75, 0x6c, 0x6c])
                value = .null
            }
            result[key] = value
            whitespace()
            if take(0x7d) { return result }
            try consume(0x2c)
            whitespace()
        }
    }

    private mutating func string() throws -> String {
        let start = index
        try consume(0x22)
        var escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if escaped {
                escaped = false
                continue
            }
            if byte == 0x5c {
                escaped = true
            } else if byte == 0x22 {
                let encoded = Data(bytes[start..<index])
                guard let value = try JSONSerialization.jsonObject(
                    with: encoded,
                    options: .fragmentsAllowed
                ) as? String else {
                    throw BrewMDMEnrollmentConfigurationError.invalid
                }
                return value
            } else if byte < 0x20 {
                throw BrewMDMEnrollmentConfigurationError.invalid
            }
        }
        throw BrewMDMEnrollmentConfigurationError.invalid
    }

    private mutating func literal(_ literal: [UInt8]) throws {
        guard index <= bytes.count, literal.count <= bytes.count - index,
              Array(bytes[index..<(index + literal.count)]) == literal
        else {
            throw BrewMDMEnrollmentConfigurationError.invalid
        }
        index += literal.count
    }

    private mutating func consume(_ expected: UInt8) throws {
        guard take(expected) else {
            throw BrewMDMEnrollmentConfigurationError.invalid
        }
    }

    private mutating func take(_ expected: UInt8) -> Bool {
        guard peek() == expected else { return false }
        index += 1
        return true
    }

    private func peek() -> UInt8? {
        index < bytes.count ? bytes[index] : nil
    }

    private mutating func whitespace() {
        while let byte = peek(), [0x20, 0x09, 0x0a, 0x0d].contains(byte) {
            index += 1
        }
    }
}
