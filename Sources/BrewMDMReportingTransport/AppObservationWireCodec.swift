import BrewMDMProtocol
import Foundation

public enum AppObservationReportLimits {
    public static let scopePageResponseBytes = 256 * 1024
    public static let defaultMaximumScopesPerPage = 100
    public static let defaultMaximumScopePages = 16
    public static let maximumTargetVersionBytes = 255
    public static let maximumPatcherLabelBytes = 255
}

public enum AppReportingScopeKindV1: Equatable, Sendable {
    case pendingApp
    case patcherProgress(expectedPatcherRelease: String, patcherLabel: String)
}

public struct AppReportingScopeV1: Equatable, Sendable {
    public let scopeId: String
    public let itemId: String
    public let kind: AppReportingScopeKindV1
    public let bundleIdentifier: String
    public let targetVersion: String
    public let issuedAt: UInt64

    public init(
        scopeId: String,
        itemId: String,
        kind: AppReportingScopeKindV1,
        bundleIdentifier: String,
        targetVersion: String,
        issuedAt: UInt64
    ) {
        self.scopeId = scopeId
        self.itemId = itemId
        self.kind = kind
        self.bundleIdentifier = bundleIdentifier
        self.targetVersion = targetVersion
        self.issuedAt = issuedAt
    }
}

public struct AppReportingScopePageV1: Equatable, Sendable {
    public let protocolVersion: UInt64
    public let scopes: [AppReportingScopeV1]
    public let nextAfter: String?

    public init(
        protocolVersion: UInt64,
        scopes: [AppReportingScopeV1],
        nextAfter: String?
    ) {
        self.protocolVersion = protocolVersion
        self.scopes = scopes
        self.nextAfter = nextAfter
    }
}

public enum AppObservationReportError: Error, Equatable, Sendable {
    case invalidScopeResponse
    case invalidReceipt
    case unauthorized
    case unavailable
    case cancelled
}

/// Strict decoder for `GET /agent/v1/app-reporting/scope` responses.
public enum AppReportingScopeDecoder {
    private static let pendingAppKeys: Set<String> = [
        "scopeId", "itemId", "kind", "bundleIdentifier", "targetVersion", "issuedAt",
    ]
    private static let datedPendingAppKeys = pendingAppKeys.union(["title", "deadlineAt"])
    private static let patcherProgressKeys: Set<String> = [
        "scopeId", "itemId", "kind", "bundleIdentifier", "targetVersion", "issuedAt",
        "expectedPatcherRelease", "patcherLabel",
    ]

    public static func decodePage(
        _ data: Data,
        maximumScopesPerPage: Int = AppObservationReportLimits.defaultMaximumScopesPerPage
    ) throws -> AppReportingScopePageV1 {
        guard data.count <= AppObservationReportLimits.scopePageResponseBytes,
              maximumScopesPerPage > 0
        else {
            throw AppObservationReportError.invalidScopeResponse
        }
        try StrictAppReportingScopeJSONPreflight.validate(data)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys) == ["protocolVersion", "scopes", "nextAfter"],
              let version = (root["protocolVersion"] as? NSNumber)?.uint64Value,
              version == AppObservationReceiptsLimitsV1.formatVersion,
              let rawScopes = root["scopes"] as? [Any],
              rawScopes.count <= maximumScopesPerPage
        else {
            throw AppObservationReportError.invalidScopeResponse
        }

        let nextAfter: String?
        if root["nextAfter"] is NSNull {
            nextAfter = nil
        } else if let cursor = root["nextAfter"] as? String,
                  isCanonicalNonNilUUID(cursor)
        {
            nextAfter = cursor
        } else {
            throw AppObservationReportError.invalidScopeResponse
        }

        var scopes: [AppReportingScopeV1] = []
        scopes.reserveCapacity(rawScopes.count)
        var seenScopeIDs: Set<String> = []
        for element in rawScopes {
            guard let object = element as? [String: Any] else {
                throw AppObservationReportError.invalidScopeResponse
            }
            let scope = try decodeScope(object)
            guard seenScopeIDs.insert(scope.scopeId).inserted else {
                throw AppObservationReportError.invalidScopeResponse
            }
            scopes.append(scope)
        }
        return AppReportingScopePageV1(
            protocolVersion: version,
            scopes: scopes,
            nextAfter: nextAfter
        )
    }

    private static func decodeScope(_ object: [String: Any]) throws -> AppReportingScopeV1 {
        guard let rawKind = object["kind"] as? String,
              let scopeId = object["scopeId"] as? String,
              isCanonicalNonNilUUID(scopeId),
              let itemId = object["itemId"] as? String,
              isCanonicalNonNilUUID(itemId),
              let bundleIdentifier = object["bundleIdentifier"] as? String,
              isValidBundleIdentifier(bundleIdentifier),
              let targetVersion = object["targetVersion"] as? String,
              isValidTargetVersion(targetVersion),
              let issuedAt = (object["issuedAt"] as? NSNumber)?.uint64Value,
              issuedAt <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds)
        else {
            throw AppObservationReportError.invalidScopeResponse
        }

        let keys = Set(object.keys)
        let kind: AppReportingScopeKindV1
        switch rawKind {
        case "pending-app":
            // The server adds this display pair after resolving the scope. Neither value is an observation input.
            if keys != pendingAppKeys {
                guard keys == datedPendingAppKeys,
                      let title = object["title"] as? String,
                      isValidNativeTitle(title),
                      let deadlineAt = (object["deadlineAt"] as? NSNumber)?.uint64Value,
                      deadlineAt > 0,
                      deadlineAt <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds)
                else {
                    throw AppObservationReportError.invalidScopeResponse
                }
            }
            kind = .pendingApp
        case "patcher-progress":
            guard keys == patcherProgressKeys,
                  let expectedRelease = object["expectedPatcherRelease"] as? String,
                  isValidPatcherRelease(expectedRelease),
                  let patcherLabel = object["patcherLabel"] as? String,
                  isValidPatcherLabel(patcherLabel)
            else {
                throw AppObservationReportError.invalidScopeResponse
            }
            kind = .patcherProgress(
                expectedPatcherRelease: expectedRelease,
                patcherLabel: patcherLabel
            )
        default:
            throw AppObservationReportError.invalidScopeResponse
        }

        return AppReportingScopeV1(
            scopeId: scopeId,
            itemId: itemId,
            kind: kind,
            bundleIdentifier: bundleIdentifier,
            targetVersion: targetVersion,
            issuedAt: issuedAt
        )
    }

    package static func isCanonicalNonNilUUID(_ value: String) -> Bool {
        guard value != "00000000-0000-0000-0000-000000000000",
              let parsed = UUID(uuidString: value)
        else {
            return false
        }
        return parsed.uuidString.lowercased() == value
    }

    private static func isValidBundleIdentifier(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty,
              UInt64(bytes.count) <= AppObservationReceiptsLimitsV1.bundleIdentifierUtf8Bytes,
              isASCIIAlphaNumeric(bytes[0])
        else {
            return false
        }
        return bytes.dropFirst().allSatisfy { byte in
            isASCIIAlphaNumeric(byte) || byte == 0x2E || byte == 0x2D
        }
    }

    private static func isValidPatcherRelease(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty,
              UInt64(bytes.count) <= AppObservationReceiptsLimitsV1.patcherReleaseAsciiBytes,
              isASCIIAlphaNumeric(bytes[0])
        else {
            return false
        }
        return bytes.dropFirst().allSatisfy { byte in
            isASCIIAlphaNumeric(byte) || byte == 0x2E || byte == 0x2B || byte == 0x2D
        }
    }

    private static func isValidTargetVersion(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty,
              bytes.count <= AppObservationReportLimits.maximumTargetVersionBytes
        else {
            return false
        }
        return bytes.allSatisfy { byte in byte >= 0x20 && byte != 0x7F }
    }

    private static func isValidNativeTitle(_ value: String) -> Bool {
        // Match native catalogue display names: trimmed UTF-8 text without ASCII controls.
        let scalars = value.unicodeScalars
        guard value.utf8.count <= CatalogueLimitsV1.managedTextUtf8BytesMaximum,
              let first = scalars.first, let last = scalars.last,
              !first.properties.isWhitespace, !last.properties.isWhitespace
        else {
            return false
        }
        return scalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }

    private static func isValidPatcherLabel(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty,
              bytes.count <= AppObservationReportLimits.maximumPatcherLabelBytes,
              value != ".",
              value != ".."
        else {
            return false
        }
        return bytes.allSatisfy { byte in
            byte >= 0x21 && byte <= 0x7E && byte != 0x2F && byte != 0x5C
        }
    }

    private static func isASCIIAlphaNumeric(_ byte: UInt8) -> Bool {
        (0x30 ... 0x39).contains(byte)
            || (0x41 ... 0x5A).contains(byte)
            || (0x61 ... 0x7A).contains(byte)
    }
}

/// Encodes bounded v1 app observation receipts canonically and verifies every
/// emitted byte slice against the pinned `AppObservationReceiptsProtocolV1` decoder.
public enum AppObservationReceiptEncoder {
    public static func encodePendingApp(_ receipt: PendingAppReceiptV1) throws -> Data {
        var evidenceObject: [String: Any] = ["result": receipt.evidence.result.rawValue]
        switch receipt.evidence.result {
        case .observed:
            guard let observedAt = receipt.evidence.observedAt,
                  let runningState = receipt.evidence.runningState
            else {
                throw AppObservationReportError.invalidReceipt
            }
            evidenceObject["observedAt"] = observedAt
            evidenceObject["runningState"] = runningState.rawValue
        case .stale:
            guard let observedAt = receipt.evidence.observedAt,
                  receipt.evidence.runningState == nil
            else {
                throw AppObservationReportError.invalidReceipt
            }
            evidenceObject["observedAt"] = observedAt
        case .unknown:
            guard receipt.evidence.observedAt == nil,
                  receipt.evidence.runningState == nil
            else {
                throw AppObservationReportError.invalidReceipt
            }
        }
        let root: [String: Any] = [
            "schemaId": receipt.schemaId,
            "protocolVersion": receipt.protocolVersion,
            "scopeId": receipt.scopeId,
            "bundleIdentifier": receipt.bundleIdentifier,
            "sampledAt": receipt.sampledAt,
            "evidence": evidenceObject,
        ]
        let data = try serializeCanonicalObject(root)
        let decoded: PendingAppReceiptV1
        do {
            decoded = try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(data)
        } catch {
            throw AppObservationReportError.invalidReceipt
        }
        guard decoded == receipt else { throw AppObservationReportError.invalidReceipt }
        return data
    }

    public static func encodePatcherProgress(_ receipt: PatcherProgressReceiptV1) throws -> Data {
        let data = try serializeCanonicalObject([
            "schemaId": receipt.schemaId,
            "protocolVersion": receipt.protocolVersion,
            "scopeId": receipt.scopeId,
            "bundleIdentifier": receipt.bundleIdentifier,
            "expectedPatcherRelease": receipt.expectedPatcherRelease,
            "sampledAt": receipt.sampledAt,
            "evidence": patcherEvidenceObject(receipt.evidence),
        ])
        guard (try? AppObservationReceiptsProtocolV1.decodePatcherProgressReceipt(data)) == receipt else {
            throw AppObservationReportError.invalidReceipt
        }
        return data
    }

    public static func encodePatcherProgress(_ receipt: PatcherProgressReceiptV2) throws -> Data {
        var signature: [String: Any] = ["result": receipt.installedSignature.result.rawValue]
        signature["teamIdentifier"] = receipt.installedSignature.teamIdentifier
        let data = try serializeCanonicalObject([
            "schemaId": receipt.schemaId,
            "protocolVersion": receipt.protocolVersion,
            "scopeId": receipt.scopeId,
            "bundleIdentifier": receipt.bundleIdentifier,
            "expectedPatcherRelease": receipt.expectedPatcherRelease,
            "sampledAt": receipt.sampledAt,
            "evidence": patcherEvidenceObject(receipt.evidence),
            "installedSignature": signature,
        ])
        guard (try? AppObservationReceiptsProtocolV1.decodePatcherProgressReceiptV2(data)) == receipt else {
            throw AppObservationReportError.invalidReceipt
        }
        return data
    }

    /// The strict decoders above refuse a member that does not belong to the result.
    private static func patcherEvidenceObject(_ evidence: PatcherProgressEvidenceV1) -> [String: Any] {
        var object: [String: Any] = ["result": evidence.result.rawValue]
        object["observedAt"] = evidence.observedAt
        object["stage"] = evidence.stage?.rawValue
        return object
    }

    private static func serializeCanonicalObject(_ root: [String: Any]) throws -> Data {
        let data: Data
        do {
            data = try JSONSerialization.data(
                withJSONObject: root,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
        } catch {
            throw AppObservationReportError.invalidReceipt
        }
        guard data.count <= DeviceAuthenticationV2Limits.authenticationIngressBytes else {
            throw AppObservationReportError.invalidReceipt
        }
        return data
    }
}

private struct StrictAppReportingScopeJSONPreflight {
    private static let unsignedIntegerMembers: Set<String> = ["protocolVersion", "issuedAt", "deadlineAt"]

    private let bytes: [UInt8]
    private var position = 0
    private var nodeCount = 0

    static func validate(_ data: Data) throws {
        guard data.count <= AppObservationReportLimits.scopePageResponseBytes else {
            throw AppObservationReportError.invalidScopeResponse
        }
        let rawBytes = Array(data)
        guard !rawBytes.starts(with: [0xEF, 0xBB, 0xBF]),
              String(data: data, encoding: .utf8) != nil
        else {
            throw AppObservationReportError.invalidScopeResponse
        }
        var parser = Self(bytes: rawBytes)
        parser.skipWhitespace()
        guard parser.position < parser.bytes.count, parser.bytes[parser.position] == 0x7B else {
            throw AppObservationReportError.invalidScopeResponse
        }
        try parser.parseValue(depth: 0, requiresUnsignedInteger: false)
        parser.skipWhitespace()
        guard parser.position == parser.bytes.count else {
            throw AppObservationReportError.invalidScopeResponse
        }
    }

    private mutating func skipWhitespace() {
        while position < bytes.count {
            let byte = bytes[position]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                position += 1
            } else {
                break
            }
        }
    }

    private mutating func parseValue(depth: Int, requiresUnsignedInteger: Bool) throws {
        nodeCount += 1
        guard nodeCount <= DeviceAuthenticationV2Limits.aggregateJsonNodes,
              position < bytes.count
        else {
            throw AppObservationReportError.invalidScopeResponse
        }
        if requiresUnsignedInteger {
            try parseCanonicalUnsignedInteger()
            return
        }
        switch bytes[position] {
        case 0x7B:
            try parseObject(depth: depth + 1)
        case 0x5B:
            try parseArray(depth: depth + 1)
        case 0x22:
            _ = try parseString()
        case 0x74:
            try consumeLiteral([0x74, 0x72, 0x75, 0x65])
        case 0x66:
            try consumeLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
        case 0x6E:
            try consumeLiteral([0x6E, 0x75, 0x6C, 0x6C])
        default:
            try parseGeneralNumber()
        }
    }

    private mutating func parseObject(depth: Int) throws {
        guard depth <= DeviceAuthenticationV2Limits.nestingDepth else {
            throw AppObservationReportError.invalidScopeResponse
        }
        position += 1
        skipWhitespace()
        if position < bytes.count, bytes[position] == 0x7D {
            position += 1
            return
        }
        var seenKeys: Set<String> = []
        while true {
            let key = try parseString()
            guard seenKeys.insert(key).inserted else {
                throw AppObservationReportError.invalidScopeResponse
            }
            skipWhitespace()
            guard position < bytes.count, bytes[position] == 0x3A else {
                throw AppObservationReportError.invalidScopeResponse
            }
            position += 1
            skipWhitespace()
            try parseValue(
                depth: depth,
                requiresUnsignedInteger: Self.unsignedIntegerMembers.contains(key)
            )
            skipWhitespace()
            guard position < bytes.count else {
                throw AppObservationReportError.invalidScopeResponse
            }
            if bytes[position] == 0x7D {
                position += 1
                return
            }
            guard bytes[position] == 0x2C else {
                throw AppObservationReportError.invalidScopeResponse
            }
            position += 1
            skipWhitespace()
        }
    }

    private mutating func parseArray(depth: Int) throws {
        guard depth <= DeviceAuthenticationV2Limits.nestingDepth else {
            throw AppObservationReportError.invalidScopeResponse
        }
        position += 1
        skipWhitespace()
        if position < bytes.count, bytes[position] == 0x5D {
            position += 1
            return
        }
        while true {
            try parseValue(depth: depth, requiresUnsignedInteger: false)
            skipWhitespace()
            guard position < bytes.count else {
                throw AppObservationReportError.invalidScopeResponse
            }
            if bytes[position] == 0x5D {
                position += 1
                return
            }
            guard bytes[position] == 0x2C else {
                throw AppObservationReportError.invalidScopeResponse
            }
            position += 1
            skipWhitespace()
        }
    }

    private mutating func parseString() throws -> String {
        guard position < bytes.count, bytes[position] == 0x22 else {
            throw AppObservationReportError.invalidScopeResponse
        }
        let start = position
        position += 1
        var escaped = false
        while position < bytes.count {
            let byte = bytes[position]
            position += 1
            if escaped {
                escaped = false
            } else if byte == 0x5C {
                escaped = true
            } else if byte == 0x22 {
                let slice = Data(bytes[start ..< position])
                guard let decoded = try? JSONDecoder().decode(String.self, from: slice) else {
                    throw AppObservationReportError.invalidScopeResponse
                }
                return decoded
            } else if byte < 0x20 {
                throw AppObservationReportError.invalidScopeResponse
            }
        }
        throw AppObservationReportError.invalidScopeResponse
    }

    private mutating func parseCanonicalUnsignedInteger() throws {
        guard position < bytes.count else {
            throw AppObservationReportError.invalidScopeResponse
        }
        let start = position
        let first = bytes[position]
        guard (0x30 ... 0x39).contains(first) else {
            throw AppObservationReportError.invalidScopeResponse
        }
        position += 1
        if first == 0x30 {
            if position < bytes.count, (0x30 ... 0x39).contains(bytes[position]) {
                throw AppObservationReportError.invalidScopeResponse
            }
        } else {
            while position < bytes.count, (0x30 ... 0x39).contains(bytes[position]) {
                position += 1
            }
        }
        if position < bytes.count {
            let next = bytes[position]
            if next == 0x2E || next == 0x65 || next == 0x45 {
                throw AppObservationReportError.invalidScopeResponse
            }
        }
        guard let text = String(bytes: bytes[start ..< position], encoding: .ascii),
              UInt64(text) != nil
        else {
            throw AppObservationReportError.invalidScopeResponse
        }
    }

    private mutating func parseGeneralNumber() throws {
        if position < bytes.count, bytes[position] == 0x2D {
            position += 1
        }
        guard position < bytes.count, (0x30 ... 0x39).contains(bytes[position]) else {
            throw AppObservationReportError.invalidScopeResponse
        }
        if bytes[position] == 0x30 {
            position += 1
        } else {
            while position < bytes.count, (0x30 ... 0x39).contains(bytes[position]) {
                position += 1
            }
        }
        if position < bytes.count, bytes[position] == 0x2E {
            position += 1
            guard position < bytes.count, (0x30 ... 0x39).contains(bytes[position]) else {
                throw AppObservationReportError.invalidScopeResponse
            }
            while position < bytes.count, (0x30 ... 0x39).contains(bytes[position]) {
                position += 1
            }
        }
        if position < bytes.count, bytes[position] == 0x65 || bytes[position] == 0x45 {
            position += 1
            if position < bytes.count, bytes[position] == 0x2B || bytes[position] == 0x2D {
                position += 1
            }
            guard position < bytes.count, (0x30 ... 0x39).contains(bytes[position]) else {
                throw AppObservationReportError.invalidScopeResponse
            }
            while position < bytes.count, (0x30 ... 0x39).contains(bytes[position]) {
                position += 1
            }
        }
    }

    private mutating func consumeLiteral(_ literal: [UInt8]) throws {
        guard position + literal.count <= bytes.count else {
            throw AppObservationReportError.invalidScopeResponse
        }
        for offset in 0 ..< literal.count {
            guard bytes[position + offset] == literal[offset] else {
                throw AppObservationReportError.invalidScopeResponse
            }
        }
        position += literal.count
    }
}
