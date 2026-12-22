import BrewMDMBuild
import BrewMDMEnrollmentTransport
import BrewMDMInventoryCollector
import BrewMDMProtocol
import CoreFoundation
import Darwin
import Foundation
import SystemConfiguration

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

/// Neither a configuration file nor a forced managed preference configures this Mac.
/// It is a waiting state, not a refusal: the daemon reports it and reads again.
package struct BrewMDMEnrollmentNotConfigured: Error, Equatable, Sendable {
    package init() {}
}

package protocol BrewMDMEnrollmentConfigurationReading: Sendable {
    /// Throws `BrewMDMEnrollmentNotConfigured` when nothing configures this Mac.
    func read() throws -> BrewMDMEnrollmentConfiguration
}

/// Reads the root-owned configuration file. When that file does not exist, the forced
/// `ManagedEnrollment` preference is the whole configuration instead.
package struct DarwinBrewMDMEnrollmentConfigurationReader: BrewMDMEnrollmentConfigurationReading {
    private static let productionPath = "/private/etc/brewmdm/enrollment.v1.json"

    private let path: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let expectedMode: mode_t
    private let managedPreference: @Sendable () -> ManagedEnrollmentPreference.Forced
    private let managedDeviceName: @Sendable () -> String

    package init() {
        path = Self.productionPath
        expectedOwnerID = 0
        expectedGroupID = 0
        expectedMode = S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH
        managedPreference = { ManagedEnrollmentPreference.forced() }
        managedDeviceName = { ManagedEnrollmentDeviceName.current() }
    }

    package init(
        testPath: String,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        expectedMode: mode_t,
        managedPreference: @escaping @Sendable () -> ManagedEnrollmentPreference.Forced = { .absent },
        managedDeviceName: @escaping @Sendable () -> String = { "Mac" }
    ) {
        path = testPath
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.expectedMode = expectedMode
        self.managedPreference = managedPreference
        self.managedDeviceName = managedDeviceName
    }

    package func read() throws -> BrewMDMEnrollmentConfiguration {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        let openError = errno
        guard descriptor >= 0 else {
            // Only a missing file hands over to the forced preference. A record that
            // exists but cannot be opened safely still refuses, so a file always wins.
            guard openError == ENOENT else {
                throw BrewMDMEnrollmentConfigurationError.unsafeRecord
            }
            return try managedConfiguration()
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

    private func managedConfiguration() throws -> BrewMDMEnrollmentConfiguration {
        switch managedPreference() {
        case .absent:
            throw BrewMDMEnrollmentNotConfigured()
        case .malformed:
            throw BrewMDMEnrollmentConfigurationError.invalid
        case let .dictionary(value):
            return try ManagedEnrollmentPreference.configuration(
                from: value,
                proposedDeviceName: managedDeviceName()
            )
        }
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

/// The forced `ManagedEnrollment` dictionary in the daemon's preference domain. It is read
/// as one value so the origin and token come from the same profile. Only a forced value
/// counts: a local default can neither choose the API origin nor supply a token. Without a
/// configuration file the dictionary is the whole configuration. With one, the file wins and
/// the dictionary may supply only a token, and only for the file's origin.
package enum ManagedEnrollmentPreference {
    package enum Forced: Equatable, Sendable {
        case absent
        case malformed
        case dictionary([String: String])
    }

    /// The closed dictionary: `origin`, and optionally `approvalOrigin` and `token`.
    private struct Entries {
        let origin: String
        let approvalOrigin: String?
        let token: String?

        init?(_ value: [String: String]) {
            guard Set(value.keys).isSubset(of: ["origin", "approvalOrigin", "token"]),
                  let origin = value["origin"]
            else { return nil }
            self.origin = origin
            approvalOrigin = value["approvalOrigin"]
            token = value["token"]
        }
    }

    static func forced() -> Forced {
        let domain = "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).daemon" as CFString
        let key = "ManagedEnrollment" as CFString
        // The daemon outlives profile installs, so it must not answer from a value
        // cached before the profile arrived.
        _ = CFPreferencesAppSynchronize(domain)
        guard CFPreferencesAppValueIsForced(key, domain) else { return .absent }
        let value = CFPreferencesCopyAppValue(key, domain)
        return classify(value, forced: CFPreferencesAppValueIsForced(key, domain))
    }

    /// A value that is not forced does not exist here, whatever it holds.
    static func classify(_ value: Any?, forced: Bool) -> Forced {
        guard forced else { return .absent }
        guard let value = value as? [String: String] else { return .malformed }
        return .dictionary(value)
    }

    static func read(origin: String) -> Data? {
        guard case let .dictionary(value) = forced() else { return nil }
        return decode(value, forced: true, origin: origin)
    }

    static func decode(_ value: [String: String]?, forced: Bool, origin: String) -> Data? {
        guard forced, let value, let entries = Entries(value),
              entries.origin == origin, let token = entries.token
        else { return nil }
        return try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            token, expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
        )
    }

    /// The whole configuration of a Mac that has no configuration file. The token is not
    /// part of it: the claim reads it from the same forced dictionary when it starts.
    /// Placement is not proposed; the server decides it.
    static func configuration(
        from value: [String: String],
        proposedDeviceName: String
    ) throws -> BrewMDMEnrollmentConfiguration {
        guard let entries = Entries(value),
              let originURL = URL(string: entries.origin),
              originURL.absoluteString == entries.origin,
              let origin = try? EnrollmentOrigin(originURL)
        else {
            throw BrewMDMEnrollmentConfigurationError.invalid
        }
        let approvalOrigin: EnrollmentApprovalOrigin?
        if let text = entries.approvalOrigin {
            guard let parsed = try? EnrollmentApprovalOrigin(text) else {
                throw BrewMDMEnrollmentConfigurationError.invalid
            }
            approvalOrigin = parsed
        } else {
            approvalOrigin = nil
        }
        return BrewMDMEnrollmentConfiguration(
            origin: origin,
            approvalOrigin: approvalOrigin,
            proposedDeviceName: proposedDeviceName,
            proposedPlacement: nil,
            enrollmentTokenSource: .profile
        )
    }
}

/// The device name a Mac proposes when a managed preference is its whole configuration:
/// its computer name and serial number, inside the protocol's device name bound.
package enum ManagedEnrollmentDeviceName {
    private static let computerNameCharacters = 48

    static func current() -> String {
        compose(
            computerName: SCDynamicStoreCopyComputerName(nil, nil).map { $0 as String },
            serialNumber: platformSerialNumber()
        )
    }

    /// Both parts are reduced to ASCII, so a character is a byte in the bound below.
    static func compose(computerName: String?, serialNumber: String?) -> String {
        let named = (computerName ?? "")
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || " ._-".contains($0)) }
            .prefix(computerNameCharacters)
            .trimmingCharacters(in: .whitespaces)
        let name = named.isEmpty ? "Mac" : named
        let serial = (serialNumber ?? "").filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let room = DeviceAuthenticationV2Limits.deviceNameUtf8Bytes - name.utf8.count - 1
        guard !serial.isEmpty, room > 0 else { return name }
        return "\(name) \(serial.prefix(room))"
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
