import BrewMDMProtocol
import Darwin
import Foundation

/// The daemon supplies the acknowledged enrolment, online response and session
/// checks. Only containment can construct the runner, workspace and run plan.
package struct ScriptPolicyAdmission: Sendable {
    private let ledger: DarwinManagedScriptRunLedger
    private let directory: String
    private let instanceID: String
    private let deviceID: String

    private static func workspaceRoot(in directory: String) -> String {
        directory + "/managed-script-workspaces"
    }

    package init(directory: String, origin: String, instanceID: String, deviceID: String, publicationID: String) throws {
        let identity = try ManagedScriptLedgerIdentity(origin: origin, instanceID: instanceID, deviceID: deviceID)
        ledger = DarwinManagedScriptRunLedger(
            directory: directory, binding: identity, expectedPublicationID: publicationID
        )
        try ledger.validateExisting()
        self.directory = directory
        self.instanceID = instanceID
        self.deviceID = deviceID
    }

    /// Clears the files of a script that was running when the daemon last stopped. Call it as the
    /// daemon starts, before any script can run.
    package static func removeLeftovers(in directory: String) {
        let root = workspaceRoot(in: directory)
        var status = stat()
        guard lstat(root, &status) == 0 else { return }
        // Making a run's directory removes every earlier one. A folder that is not the
        // account's own private one is refused and left alone.
        try? ManagedScriptWorkspace(rootPath: root, body: Data()).remove()
    }

    package func retryPending(
        gate: any HomebrewContainmentInvocationGating, send: @Sendable (Data) async throws -> Void
    ) async throws {
        try await ledger.deliverPending(gate: gate, send: send)
    }

    package func apply(
        onlineResponse: Data,
        containment: (gate: any HomebrewContainmentInvocationGating, coordinator: HomebrewContainmentCoordinator),
        now: @escaping @Sendable () -> UInt64,
        activityChanged: @escaping @Sendable (Bool) -> Void = { _ in },
        checkBinding: @escaping @Sendable () throws -> Void, send: @Sendable (Data) async throws -> Void
    ) async throws {
        let bounds = ManagedScriptManifestLimits.pinned.admin
        guard let limits = ManagedScriptLimits(
            bodyBytes: bounds.bodyBytes.upperBound, outputBytes: bounds.outputBytesPerStream.upperBound,
            timeoutSeconds: bounds.timeoutMilliseconds.upperBound / 1000
        ) else { throw ManagedScriptPolicyError.invalidManifest }
        let authority = ManagedScriptOnlineAuthority(
            original: onlineResponse, instanceID: instanceID, deviceID: deviceID, now: now, checkBinding: checkBinding
        )
        var runner = MacOSManagedScriptRunner(workspaceRoot: Self.workspaceRoot(in: directory), limits: limits)
        runner.activityChanged = activityChanged
        let plan = ManagedScriptRunPlan(
            authority: authority, ledger: ledger,
            runner: runner,
            now: now
        )
        try await ManagedScriptContainmentAdapter(
            invocationGate: containment.gate, coordinator: containment.coordinator, plan: plan
        ).runAndDeliver(send: send)
    }

    /// Check the complete wire record again on every delivery, including after restart.
    package func resultIdentity(_ body: Data) throws -> (runID: String, maximumBytes: Int) {
        let run = try decodeManagedScriptResultV1(body)
        let maximumBytes: UInt64
        switch run.purpose {
        case ManagedScriptV1Constants.purposeAdmin: maximumBytes = ManagedScriptLimitsV1.adminResultIngressBytes
        case ManagedScriptV1Constants.purposeAttribute: maximumBytes = ManagedScriptLimitsV1.attributeResultIngressBytes
        default: throw ManagedScriptPolicyError.invalidEntry
        }
        guard run.instanceId == instanceID, run.deviceId == deviceID, UInt64(body.count) <= maximumBytes
        else { throw ManagedScriptPolicyError.invalidEntry }
        return (run.runId, Int(maximumBytes))
    }
}
