import BrewMDMManagedScript
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("managed script result record")
struct ManagedScriptResultRecordTests {
    @Test("an exited run is bound to its enrolment, policy revision, script revision and run")
    func encodesBoundEvidence() throws {
        let result = ManagedScriptResult(
            script: adminScript(),
            outcome: .exited(status: 7),
            standardOutput: ManagedScriptOutput(text: "fixture\n", truncated: false),
            standardError: ManagedScriptOutput(text: "password=[REDACTED]", truncated: true),
            durationMilliseconds: 25
        )

        let record = try decoded(ManagedScriptResultRecordV1.encode(run(result), limits: managedScriptManifestLimits()))

        #expect(Set(record.keys) == [
            "schemaId", "instanceId", "deviceId", "effectiveRevision", "scriptId", "scriptRevision", "runId",
            "purpose", "startedAt", "durationMilliseconds", "outcome", "stdout", "stderr",
        ])
        #expect(record["schemaId"] as? String == "urn:brewmdm:protocol:managed-script-result:v1")
        #expect(record["instanceId"] as? String == "30000000-0000-4000-8000-000000000001")
        #expect(record["deviceId"] as? String == "30000000-0000-4000-8000-000000000002")
        #expect((record["effectiveRevision"] as? NSNumber)?.intValue == 20)
        #expect(record["scriptId"] as? String == "10000000-0000-4000-8000-000000000001")
        #expect((record["scriptRevision"] as? NSNumber)?.intValue == 7)
        #expect(record["runId"] as? String == "40000000-0000-4000-8000-000000000001")
        #expect(record["purpose"] as? String == "admin")
        #expect((record["startedAt"] as? NSNumber)?.intValue == 1_800_000_001)
        #expect((record["durationMilliseconds"] as? NSNumber)?.intValue == 25)
        let outcome = try #require(record["outcome"] as? [String: Any])
        #expect(outcome["kind"] as? String == "exited")
        #expect((outcome["exitCode"] as? NSNumber)?.intValue == 7)
        let stderr = try #require(record["stderr"] as? [String: Any])
        #expect(Set(stderr.keys) == ["maskedText", "truncated"])
        #expect(stderr["maskedText"] as? String == "password=[REDACTED]")
        #expect(stderr["truncated"] as? Bool == true)
    }

    @Test("invalid device ids and unsafe policy revisions cannot become result records", arguments: [
        ("not-a-device-id", UInt64(20)),
        ("30000000-0000-4000-8000-000000000002", UInt64(9_007_199_254_740_992)),
    ])
    func refusesMalformedBinding(deviceId: String, revision: UInt64) throws {
        let limits = try managedScriptManifestLimits()
        let result = ManagedScriptResult(script: adminScript(), outcome: .refused(.contextUnavailable))
        let invalid = run(result, deviceId: deviceId, effectiveRevision: revision)

        #expect(throws: ManagedScriptResultRecordError.outOfBounds) {
            try ManagedScriptResultRecordV1.encode(invalid, limits: limits)
        }
    }

    @Test("a refused run carries no streams and names the protocol's reason", arguments: [
        (ManagedScriptRefusal.contextUnavailable, "containment-unavailable"),
        (.runningAsRoot, "containment-unavailable"),
        (.workspaceUnavailable, "containment-unavailable"),
        (.launchFailed, "containment-unavailable"),
        (.interpreterUnavailable, "interpreter-unavailable"),
        (.bodyRejected, "not-authorised"),
    ])
    func encodesRefusal(refusal: ManagedScriptRefusal, reason: String) throws {
        let result = ManagedScriptResult(script: adminScript(), outcome: .refused(refusal))

        let record = try decoded(ManagedScriptResultRecordV1.encode(run(result), limits: managedScriptManifestLimits()))

        let outcome = try #require(record["outcome"] as? [String: Any])
        #expect(Set(outcome.keys) == ["kind", "reason"])
        #expect(outcome["reason"] as? String == reason)
        #expect(record["stdout"] is NSNull)
        #expect(record["stderr"] is NSNull)
    }

    @Test("the duration is reported within the manifest bound")
    func holdsDurationToManifest() throws {
        let limits = try managedScriptManifestLimits()
        let result = ManagedScriptResult(
            script: adminScript(), outcome: .timedOut,
            durationMilliseconds: limits.durationMilliseconds.upperBound + 5000
        )

        let record = try decoded(ManagedScriptResultRecordV1.encode(run(result), limits: limits))

        #expect((record["durationMilliseconds"] as? NSNumber)?.uint64Value == limits.durationMilliseconds.upperBound)
        #expect((record["outcome"] as? [String: Any])?["kind"] as? String == "timed-out")
    }

    @Test("a stream longer than the signed per-stream bound is refused, not cut")
    func refusesStreamOverSignedBound() throws {
        let result = ManagedScriptResult(
            script: adminScript(outputBytesPerStream: 4), outcome: .exited(status: 0),
            standardOutput: ManagedScriptOutput(text: "abcde", truncated: false)
        )

        #expect(throws: ManagedScriptResultRecordError.outOfBounds) {
            try ManagedScriptResultRecordV1.encode(run(result), limits: managedScriptManifestLimits())
        }
    }

    @Test("the wire result carries the complete typed observation for the issued revision")
    func encodesTypedObservation() throws {
        func check(_ type: CustomAttributeValueTypeV1, _ text: String, _ expected: ManagedScriptAttributeValueV1) throws {
            let result = ManagedScriptResult(
                script: attributeScript(revision: 3, valueType: type), outcome: .exited(status: 0),
                standardOutput: ManagedScriptOutput(text: text, truncated: false)
            )
            let bytes = try ManagedScriptResultRecordV1.encode(run(result), limits: managedScriptManifestLimits())
            let record = try decodeManagedScriptResultV1(bytes)
            #expect(record.scriptRevision == 3)
            #expect(record.attribute == ManagedScriptResultAttributeV1(
                definitionId: "20000000-0000-4000-8000-000000000001", valueType: type.rawValue, value: expected
            ))
        }
        try check(.integer, "-42\n", .integer(-42))
        try check(.boolean, "True\n", .boolean(true))
        try check(.string, "  fixture  \n", .string("fixture"))
        try check(.dateTime, "2026-12-19T11:30:00+01:00\n", .string("2026-12-19T10:30:00Z"))
    }

    @Test("failed and cut runs have no observation, a complete invalid value is unparseable")
    func incompleteObservation() throws {
        func check(_ outcome: ManagedScriptOutcome, cutOutput: Bool = false, cutError: Bool = false) throws {
            let result = ManagedScriptResult(
                script: attributeScript(revision: 2, valueType: .integer), outcome: outcome,
                standardOutput: ManagedScriptOutput(text: "42.5\n", truncated: cutOutput),
                standardError: ManagedScriptOutput(text: "", truncated: cutError)
            )
            let bytes = try ManagedScriptResultRecordV1.encode(run(result), limits: managedScriptManifestLimits())
            let record = try decodeManagedScriptResultV1(bytes)
            if outcome == .exited(status: 0), !cutOutput, !cutError {
                #expect(record.attribute == ManagedScriptResultAttributeV1(unavailableReason: "unparseable"))
            } else {
                #expect(record.attribute == nil)
            }
        }
        try check(.timedOut)
        try check(.exited(status: 7))
        try check(.exited(status: 0), cutOutput: true)
        try check(.exited(status: 0), cutError: true)
        try check(.exited(status: 0))
    }

    @Test("an attribute run supplies its output only while its policy and script revisions are current")
    func feedsCurrentAttributeOnly() throws {
        let script = attributeScript(revision: 2, valueType: .boolean)
        let result = ManagedScriptResult(
            script: script, outcome: .exited(status: 0),
            standardOutput: ManagedScriptOutput(text: "true\n", truncated: false),
            standardError: ManagedScriptOutput(text: "", truncated: true)
        )
        let attributeRun = run(result)

        let output = try #require(
            ManagedScriptAttributeFeed.output(for: attributeRun, current: [script], effectiveRevision: 20)
        )
        #expect(output == ManagedScriptAttributeOutput(
            definitionId: "20000000-0000-4000-8000-000000000001", valueType: .boolean, exitStatus: 0,
            standardOutput: "true\n", truncated: true
        ))

        let stale: [([ManagedScript], UInt64)] = [
            ([script], 21),
            ([attributeScript(revision: 3, valueType: .boolean)], 20),
            ([attributeScript(revision: 2, valueType: .string)], 20),
            ([], 20),
        ]
        for (scripts, revision) in stale {
            #expect(ManagedScriptAttributeFeed.output(for: attributeRun, current: scripts, effectiveRevision: revision) == nil)
        }
        let admin = run(ManagedScriptResult(script: adminScript(), outcome: .exited(status: 0)))
        #expect(ManagedScriptAttributeFeed.output(for: admin, current: [adminScript()], effectiveRevision: 20) == nil)
    }

    @Test("an attribute run that did not exit by itself supplies no exit status")
    func feedsNoExitStatusWithoutExit() throws {
        let script = attributeScript(revision: 2, valueType: .integer)
        let timedOut = run(ManagedScriptResult(script: script, outcome: .timedOut))

        let output = try #require(ManagedScriptAttributeFeed.output(for: timedOut, current: [script], effectiveRevision: 20))

        #expect(output.exitStatus == nil)
    }
}

private func run(
    _ result: ManagedScriptResult,
    deviceId: String = "30000000-0000-4000-8000-000000000002",
    effectiveRevision: UInt64 = 20
) -> ManagedScriptRun {
    ManagedScriptRun(
        binding: ManagedScriptRunBinding(
            instanceId: "30000000-0000-4000-8000-000000000001",
            deviceId: deviceId,
            effectiveRevision: effectiveRevision,
            runId: "40000000-0000-4000-8000-000000000001",
            startedAt: 1_800_000_001
        ),
        result: result
    )
}

private func adminScript(outputBytesPerStream: Int = 128) -> ManagedScript {
    ManagedScript(
        identity: "10000000-0000-4000-8000-000000000001", revision: 7, purpose: .admin, interpreter: .zsh,
        executionContext: .coordinatorRoot, schedule: .once,
        runLimits: ManagedScriptRunLimits(timeoutMilliseconds: 1000, outputBytesPerStream: outputBytesPerStream),
        body: "# Inert fixture"
    )
}

private func attributeScript(revision: UInt64, valueType: CustomAttributeValueTypeV1) -> ManagedScript {
    ManagedScript(
        identity: "10000000-0000-4000-8000-000000000002", revision: revision,
        purpose: .attribute(ManagedScriptAttributeBinding(
            definitionId: "20000000-0000-4000-8000-000000000001", valueType: valueType
        )),
        interpreter: .bash, executionContext: .daemonNonRoot, schedule: .every(seconds: 3600),
        runLimits: ManagedScriptRunLimits(timeoutMilliseconds: 1000, outputBytesPerStream: 128),
        body: "# Inert fixture"
    )
}

private func decoded(_ bytes: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
}
