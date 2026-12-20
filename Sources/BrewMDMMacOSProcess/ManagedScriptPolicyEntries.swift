import BrewMDMProtocol
import Foundation

/// The bounds for one script purpose, read from the protocol's managed script
/// limits manifest. Byte bounds count UTF-8 bytes.
package struct ManagedScriptPurposeLimits: Equatable, Sendable {
    package let maximumScripts: Int
    package let bodyBytes: ClosedRange<Int>
    package let timeoutMilliseconds: ClosedRange<UInt64>
    package let outputBytesPerStream: ClosedRange<Int>
    package let intervalSeconds: ClosedRange<UInt64>
    /// The most masked text one result stream may carry.
    package let outputTextBytes: Int
    /// The most bytes one encoded result record may take.
    package let resultIngressBytes: Int
}

/// Every numeric bound for managed scripts, from the limits manifest's bytes.
/// Nothing here has a default: a manifest that lacks a bound is refused.
package struct ManagedScriptManifestLimits: Equatable, Sendable {
    package static let manifestID = "urn:brewmdm:protocol:managed-script-limits:v1"

    package let admin: ManagedScriptPurposeLimits
    package let attribute: ManagedScriptPurposeLimits
    package let durationMilliseconds: ClosedRange<UInt64>
    package let exitCodes: ClosedRange<UInt64>
    package let signals: ClosedRange<UInt64>

    /// The shipped manifest is compiled into the protocol dependency.
    package static let pinned = ManagedScriptManifestLimits()

    private init() {
        typealias Wire = ManagedScriptLimitsV1
        admin = ManagedScriptPurposeLimits(
            maximumScripts: Int(Wire.adminScriptsPerPolicy),
            bodyBytes: Int(Wire.adminBodyMinimumBytes)...Int(Wire.adminBodyUTF8Bytes),
            timeoutMilliseconds: Wire.adminTimeoutMillisecondsMinimum...Wire.adminTimeoutMillisecondsMaximum,
            outputBytesPerStream: Int(Wire.adminOutputBytesPerStreamMinimum)...Int(Wire.adminOutputBytesPerStreamMaximum),
            intervalSeconds: Wire.adminIntervalSecondsMinimum...Wire.adminIntervalSecondsMaximum,
            outputTextBytes: Int(Wire.adminOutputTextUTF8Bytes), resultIngressBytes: Int(Wire.adminResultIngressBytes)
        )
        attribute = ManagedScriptPurposeLimits(
            maximumScripts: Int(Wire.attributeScriptsPerPolicy),
            bodyBytes: Int(Wire.attributeBodyMinimumBytes)...Int(Wire.attributeBodyUTF8Bytes),
            timeoutMilliseconds: Wire.attributeTimeoutMillisecondsMinimum...Wire.attributeTimeoutMillisecondsMaximum,
            outputBytesPerStream: Int(Wire.attributeOutputBytesPerStreamMinimum)...Int(Wire.attributeOutputBytesPerStreamMaximum),
            intervalSeconds: Wire.attributeIntervalSecondsMinimum...Wire.attributeIntervalSecondsMaximum,
            outputTextBytes: Int(Wire.attributeOutputTextUTF8Bytes), resultIngressBytes: Int(Wire.attributeResultIngressBytes)
        )
        durationMilliseconds = Wire.durationMillisecondsMinimum...Wire.durationMillisecondsMaximum
        exitCodes = Wire.exitCodeMinimum...Wire.exitCodeMaximum
        signals = Wire.signalMinimum...Wire.signalMaximum
    }

    package init(manifest: Data) throws {
        guard let root = try? JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              root["$id"] as? String == Self.manifestID,
              let definitions = root["$defs"] as? [String: Any]
        else { throw ManagedScriptPolicyError.invalidManifest }
        let reader = ManagedScriptManifestReader(definitions: definitions)
        admin = try reader.purpose("admin")
        attribute = try reader.purpose("attribute")
        durationMilliseconds = try reader.range("durationMilliseconds", "minimum", "maximum")
        exitCodes = try reader.range("exitCode", "minimum", "maximum")
        signals = try reader.range("signal", "minimum", "maximum")
    }

    package func limits(for purpose: ManagedScriptPurpose) -> ManagedScriptPurposeLimits {
        switch purpose {
        case .admin: admin
        case .attribute: attribute
        }
    }
}

private struct ManagedScriptManifestReader {
    let definitions: [String: Any]

    func purpose(_ name: String) throws -> ManagedScriptPurposeLimits {
        let maximumScripts = try count(name + "Count", "maxContains")
        let bodyBytes = try countRange(name + "Body", "minLength", "maxLength")
        let timeout = try range(name + "TimeoutMilliseconds", "minimum", "maximum")
        let output = try countRange(name + "OutputBytesPerStream", "minimum", "maximum")
        let interval = try range(name + "IntervalSeconds", "minimum", "maximum")
        let outputText = try count(name + "OutputText", "maxLength")
        let ingress = try count(name + "ResultIngressBytes", "maximum")
        return ManagedScriptPurposeLimits(
            maximumScripts: maximumScripts,
            bodyBytes: bodyBytes,
            timeoutMilliseconds: timeout,
            outputBytesPerStream: output,
            intervalSeconds: interval,
            outputTextBytes: outputText,
            resultIngressBytes: ingress
        )
    }

    func range(_ definition: String, _ lower: String, _ upper: String) throws -> ClosedRange<UInt64> {
        let low = try value(definition, lower)
        let high = try value(definition, upper)
        guard low <= high else { throw ManagedScriptPolicyError.invalidManifest }
        return low...high
    }

    private func countRange(_ definition: String, _ lower: String, _ upper: String) throws -> ClosedRange<Int> {
        let bounds = try range(definition, lower, upper)
        guard let low = Int(exactly: bounds.lowerBound), let high = Int(exactly: bounds.upperBound) else {
            throw ManagedScriptPolicyError.invalidManifest
        }
        return low...high
    }

    private func count(_ definition: String, _ keyword: String) throws -> Int {
        let number = try value(definition, keyword)
        guard let result = Int(exactly: number) else { throw ManagedScriptPolicyError.invalidManifest }
        return result
    }

    private func value(_ definition: String, _ keyword: String) throws -> UInt64 {
        guard let object = definitions[definition] as? [String: Any],
              let value = ManagedScriptJSON.unsigned(object[keyword])
        else { throw ManagedScriptPolicyError.invalidManifest }
        return value
    }
}

package enum ManagedScriptPolicyError: Error, Equatable, Sendable {
    case invalidManifest
    case invalidEntry
}

/// The strict reader of the signed `managedScripts` list (managed script entry
/// v2, in effective policy v6). It never repairs, reorders, defaults or expands
/// anything: one entry outside the closed schema or the manifest refuses the
/// whole list, so no entry of a refused policy gains authority.
package enum ManagedScriptPolicyEntries {
    private static let entryKeys: Set<String> = [
        "scriptId", "scriptRevision", "purpose", "interpreter", "executionContext", "body", "schedule",
        "runLimits",
    ]

    /// Decodes the list as it appears in the verified canonical payload.
    package static func decode(_ value: Any, limits: ManagedScriptManifestLimits) throws -> [ManagedScript] {
        guard let entries = value as? [Any], !entries.isEmpty else { throw ManagedScriptPolicyError.invalidEntry }
        let scripts = try entries.map { try entry($0, limits: limits) }
        let ascending = zip(scripts, scripts.dropFirst()).allSatisfy { earlier, later in
            Data(earlier.identity.utf8).lexicographicallyPrecedes(Data(later.identity.utf8))
        }
        let adminCount = scripts.filter { $0.purpose == .admin }.count
        guard ascending,
              adminCount <= limits.admin.maximumScripts,
              scripts.count - adminCount <= limits.attribute.maximumScripts
        else { throw ManagedScriptPolicyError.invalidEntry }
        return scripts
    }

    private static func entry(_ value: Any, limits: ManagedScriptManifestLimits) throws -> ManagedScript {
        guard let object = value as? [String: Any] else { throw ManagedScriptPolicyError.invalidEntry }
        let entryPurpose = try purpose(of: object)
        let bounds = limits.limits(for: entryPurpose)
        let expectedKeys = entryPurpose == .admin ? entryKeys : entryKeys.union(["attribute"])
        guard Set(object.keys) == expectedKeys,
              let identity = object["scriptId"] as? String, ManagedScriptJSON.isCanonicalUUID(identity),
              let revision = ManagedScriptJSON.unsigned(object["scriptRevision"]), revision > 0,
              let interpreter = (object["interpreter"] as? String).flatMap(ManagedScriptInterpreter.init(rawValue:)),
              let context = (object["executionContext"] as? String)
                  .flatMap(ManagedScriptExecutionContext.init(rawValue:)),
              context.isAllowed(for: entryPurpose),
              let body = object["body"] as? String,
              !body.utf8.contains(0), bounds.bodyBytes.contains(body.utf8.count)
        else { throw ManagedScriptPolicyError.invalidEntry }
        let entrySchedule = try schedule(object["schedule"], bounds: bounds)
        let entryLimits = try runLimits(object["runLimits"], bounds: bounds)
        return ManagedScript(
            identity: identity,
            revision: revision,
            purpose: entryPurpose,
            interpreter: interpreter,
            executionContext: context,
            schedule: entrySchedule,
            runLimits: entryLimits,
            body: body
        )
    }

    private static func purpose(of object: [String: Any]) throws -> ManagedScriptPurpose {
        switch object["purpose"] as? String ?? "" {
        case "admin":
            return .admin
        case "attribute":
            guard let attribute = object["attribute"] as? [String: Any],
                  Set(attribute.keys) == ["definitionId", "valueType"],
                  let definitionId = attribute["definitionId"] as? String,
                  ManagedScriptJSON.isCanonicalUUID(definitionId),
                  let valueType = (attribute["valueType"] as? String).flatMap(CustomAttributeValueTypeV1.init(rawValue:))
            else { throw ManagedScriptPolicyError.invalidEntry }
            return .attribute(ManagedScriptAttributeBinding(definitionId: definitionId, valueType: valueType))
        default:
            throw ManagedScriptPolicyError.invalidEntry
        }
    }

    private static func schedule(_ value: Any?, bounds: ManagedScriptPurposeLimits) throws -> ManagedScriptSchedule {
        guard let object = value as? [String: Any] else { throw ManagedScriptPolicyError.invalidEntry }
        switch object["kind"] as? String ?? "" {
        case "once" where Set(object.keys) == ["kind"]:
            return .once
        case "recurring" where Set(object.keys) == ["kind", "intervalSeconds"]:
            guard let seconds = ManagedScriptJSON.unsigned(object["intervalSeconds"]),
                  bounds.intervalSeconds.contains(seconds)
            else { throw ManagedScriptPolicyError.invalidEntry }
            return .every(seconds: seconds)
        default:
            throw ManagedScriptPolicyError.invalidEntry
        }
    }

    private static func runLimits(_ value: Any?, bounds: ManagedScriptPurposeLimits) throws -> ManagedScriptRunLimits {
        guard let object = value as? [String: Any],
              Set(object.keys) == ["timeoutMilliseconds", "outputBytesPerStream"],
              let timeout = ManagedScriptJSON.unsigned(object["timeoutMilliseconds"]),
              bounds.timeoutMilliseconds.contains(timeout),
              let output = ManagedScriptJSON.unsigned(object["outputBytesPerStream"]).flatMap({ Int(exactly: $0) }),
              bounds.outputBytesPerStream.contains(output)
        else { throw ManagedScriptPolicyError.invalidEntry }
        return ManagedScriptRunLimits(timeoutMilliseconds: timeout, outputBytesPerStream: output)
    }
}

enum ManagedScriptJSON {
    /// A JSON integer from zero to the protocol's largest safe integer. A
    /// boolean, a fraction or a negative number is not one.
    static func unsigned(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber,
              String(cString: number.objCType) != "c",
              number.doubleValue >= 0,
              number.doubleValue <= Double(EffectivePolicyV2Generated.maximumSafeInteger),
              number.doubleValue.rounded(.towardZero) == number.doubleValue
        else { return nil }
        return number.uint64Value
    }

    static func isCanonicalUUID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }
}
