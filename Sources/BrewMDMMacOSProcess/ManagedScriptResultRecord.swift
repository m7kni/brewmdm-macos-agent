import BrewMDMInventoryCollector
import BrewMDMManagedScript
import BrewMDMProtocol
import Foundation

package enum ManagedScriptResultRecordError: Error, Equatable, Sendable {
    case outOfBounds
}

/// Encodes the bounded evidence of one run as a managed script result v1
/// record. The streams hold text the runner has already masked by key and
/// capped after masking; raw output never reaches here. An observation belongs
/// to this issuance, not to a later definition. The receiver checks currency
/// before applying the value.
package enum ManagedScriptResultRecordV1 {
    package static let schemaID = "urn:brewmdm:protocol:managed-script-result:v1"

    package static func encode(_ run: ManagedScriptRun, limits: ManagedScriptManifestLimits) throws -> Data {
        let result = run.result
        let bounds = limits.limits(for: result.purpose)
        let outcomeObject = try outcome(result.outcome, limits: limits)
        var record: [String: Any] = [
            "schemaId": schemaID,
            "instanceId": run.binding.instanceId,
            "deviceId": run.binding.deviceId,
            "effectiveRevision": NSNumber(value: run.binding.effectiveRevision),
            "scriptId": result.identity,
            "scriptRevision": NSNumber(value: result.revision),
            "runId": run.binding.runId,
            "purpose": result.purpose.wireValue,
            "startedAt": NSNumber(value: run.binding.startedAt),
            // Observed time, held within the manifest bound: teardown after a
            // timeout can take longer than the run was allowed.
            "durationMilliseconds": NSNumber(value: min(
                max(result.durationMilliseconds, limits.durationMilliseconds.lowerBound),
                limits.durationMilliseconds.upperBound
            )),
            "outcome": outcomeObject,
        ]
        if carriesStreams(result.outcome) {
            let streamBytes = min(result.outputBytesPerStream, bounds.outputTextBytes)
            record["stdout"] = try stream(result.standardOutput, bytes: streamBytes)
            record["stderr"] = try stream(result.standardError, bytes: streamBytes)
            if let attribute = observation(result) { record["attribute"] = attribute }
        } else {
            record["stdout"] = NSNull()
            record["stderr"] = NSNull()
        }
        let bytes = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
        // The signed stream caps can be tighter than the protocol. Keep both
        // checks: the wire decoder also enforces UUIDs and safe integers.
        guard bytes.count <= bounds.resultIngressBytes,
              (try? decodeManagedScriptResultV1(bytes)) != nil
        else { throw ManagedScriptResultRecordError.outOfBounds }
        return bytes
    }

    /// Only complete successes can carry a typed observation or a parse failure.
    private static func observation(_ result: ManagedScriptResult) -> [String: Any]? {
        guard case .attribute(let binding) = result.purpose, result.outcome == .exited(status: 0),
              !result.standardOutput.truncated, !result.standardError.truncated else { return nil }
        let value: Any
        switch CustomAttributeOutputParser.parse(result.standardOutput.text, as: binding.valueType) {
        case .boolean(let flag): value = flag
        case .integer(let number): value = NSNumber(value: number)
        case .string(let text): value = text
        case .null: return ["unavailableReason": ManagedScriptV1Constants.resultAttributeUnavailableUnparseable]
        }
        return ["definitionId": binding.definitionId, "valueType": binding.valueType.rawValue, "value": value]
    }

    /// The protocol's refusal reasons. A refusal is reported, never retried in
    /// another context.
    package static func reason(_ refusal: ManagedScriptRefusal) -> String {
        switch refusal {
        case .interpreterUnavailable: "interpreter-unavailable"
        case .bodyRejected: "not-authorised"
        case .contextUnavailable, .runningAsRoot, .workspaceUnavailable, .launchFailed: "containment-unavailable"
        }
    }

    private static func outcome(_ outcome: ManagedScriptOutcome, limits: ManagedScriptManifestLimits) throws -> [String: Any] {
        switch outcome {
        case .exited(let status):
            guard status >= 0, limits.exitCodes.contains(UInt64(status)) else {
                throw ManagedScriptResultRecordError.outOfBounds
            }
            return ["kind": "exited", "exitCode": NSNumber(value: status)]
        case .signalled(let signal):
            guard signal >= 0, limits.signals.contains(UInt64(signal)) else {
                throw ManagedScriptResultRecordError.outOfBounds
            }
            return ["kind": "signalled", "signal": NSNumber(value: signal)]
        case .timedOut:
            return ["kind": "timed-out"]
        case .cancelled:
            return ["kind": "cancelled"]
        case .outputUnavailable:
            return ["kind": "output-unavailable"]
        case .refused(let refusal):
            return ["kind": "refused", "reason": reason(refusal)]
        }
    }

    /// A refused run and one whose output could not be read have no streams.
    private static func carriesStreams(_ outcome: ManagedScriptOutcome) -> Bool {
        switch outcome {
        case .refused, .outputUnavailable: false
        case .exited, .signalled, .timedOut, .cancelled: true
        }
    }

    /// A stream over its bound is refused, not cut here: the runner already
    /// cut it after masking, so a longer one is a fault.
    private static func stream(_ output: ManagedScriptOutput, bytes: Int) throws -> [String: Any] {
        guard output.text.utf8.count <= bytes else { throw ManagedScriptResultRecordError.outOfBounds }
        return ["maskedText": output.text, "truncated": NSNumber(value: output.truncated)]
    }
}

/// The inert output of one attribute script run, in the shape the existing
/// custom attribute values reporter takes. It holds no script, interpreter,
/// path or command, and nothing here starts a process.
package struct ManagedScriptAttributeOutput: Equatable, Sendable {
    package let definitionId: String
    package let valueType: CustomAttributeValueTypeV1
    /// Nil unless the script exited by itself.
    package let exitStatus: Int32?
    package let standardOutput: String
    /// True when either stream was cut: a value needs both whole.
    package let truncated: Bool
}

package enum ManagedScriptAttributeFeed {
    /// The output a run supplies to its attribute, or nil. Only a run started
    /// under the current policy revision, of a script revision that policy
    /// still authorises for the same attribute and type, supplies one. A late
    /// or withdrawn run stays evidence and never becomes a newer value.
    package static func output(
        for run: ManagedScriptRun, current scripts: [ManagedScript], effectiveRevision: UInt64
    ) -> ManagedScriptAttributeOutput? {
        let result = run.result
        guard case .attribute(let binding) = result.purpose,
              run.binding.effectiveRevision == effectiveRevision,
              scripts.contains(where: {
                  $0.identity == result.identity && $0.revision == result.revision && $0.purpose == result.purpose
              })
        else { return nil }
        var exitStatus: Int32?
        if case .exited(let status) = result.outcome { exitStatus = status }
        return ManagedScriptAttributeOutput(
            definitionId: binding.definitionId,
            valueType: binding.valueType,
            exitStatus: exitStatus,
            standardOutput: result.standardOutput.text,
            truncated: result.standardOutput.truncated || result.standardError.truncated
        )
    }
}
