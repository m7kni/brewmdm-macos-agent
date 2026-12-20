import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMReportingTransport
import Foundation

struct HomebrewRemotePolicyConvergenceRefresher: HomebrewRemotePolicyConvergenceRefreshing {
    let refreshOnline: @Sendable (DeviceSessionCredential?) async throws -> (acceptance: PolicyTrustAcceptance, originalV11: Data?)
    let policyProvider: any HomebrewPolicyEnforcementContextProviding
    let scripts: ManagedScriptDaemonCycle
    let upgradeSafetyDrainer: any HomebrewRemoteUpgradeSafetyDraining
    let logger: any BrewMDMEndpointLogging

    func refresh() async {
        // Failed evidence delivery must not block ordinary enforcement or authorise cached work.
        let ready = try? await scripts.prepare()
        guard let online = try? await refreshOnline(ready?.credential) else { return }
        if online.acceptance == .accepted {
            if let policy = try? await policyProvider.enforcementContext() {
                await upgradeSafetyDrainer.syncPolicy(policy)
            }
            logger.record(.init(component: .daemon, event: .policyConverged))
        }
        if let ready, let original = online.originalV11 {
            try? await scripts.run(original: original, ready: ready)
        }
    }
}

/// A readiness decision lasts only for the current convergence cycle. The
/// publication and outstanding evidence survive session and process changes.
struct ManagedScriptDaemonCycle: Sendable {
    let custodian: BrewMDMEnrollmentCustodian
    let bindingStore: any BrewMDMEnrollmentBindingStoring
    let keyProvider: any DeviceIdentityKeyProvider
    let gate: any HomebrewContainmentInvocationGating
    let coordinator: HomebrewContainmentCoordinator
    let now: @Sendable () -> UInt64
    var makeTransport: @Sendable (URL) throws -> URLSessionAgentHTTPTransport = { try URLSessionAgentHTTPTransport(baseOrigin: $0) }

    struct Ready: Sendable {
        let ledger: DarwinManagedScriptRunLedger
        let workspace: String
        let binding: BrewMDMEnrollmentBinding
        let publicKey: Data
        let transport: URLSessionAgentHTTPTransport
        let credential: DeviceSessionCredential
        let custodian: BrewMDMEnrollmentCustodian
        let checkSession: @Sendable () throws -> Void

        init(ledger: DarwinManagedScriptRunLedger, workspace: String, binding: BrewMDMEnrollmentBinding,
             publicKey: Data, transport: URLSessionAgentHTTPTransport, credential: DeviceSessionCredential,
             custodian: BrewMDMEnrollmentCustodian) {
            self.ledger = ledger
            self.workspace = workspace
            self.binding = binding
            self.publicKey = publicKey
            self.transport = transport
            self.credential = credential
            self.custodian = custodian
            // Capture before the online refresh. A 401 and replacement session
            // may refresh ordinary policy but cannot authorise this cycle's run.
            checkSession = custodian.scriptSessionCheck(for: credential)
        }

        func retryPending(gate: any HomebrewContainmentInvocationGating) async throws {
            try await ledger.deliverPending(gate: gate) { try await send($0) }
        }

        func send(_ body: Data) async throws {
            try await custodian.requireCurrentReportingSession(credential, binding: binding)
            try await transport.submitManagedScriptResult(
                body, origin: binding.origin, instanceID: binding.instanceID, deviceID: binding.deviceID,
                credential: credential
            )
            try await custodian.requireCurrentReportingSession(credential, binding: binding)
        }
    }

    func prepare() async throws -> Ready {
        guard let disk = bindingStore as? DarwinBrewMDMEnrollmentBindingStore else {
            throw ScriptReplayBootstrapError.refused
        }
        let context = try await custodian.verifiedReportingContext()
        let binding = context.binding
        let transport = try makeTransport(context.origin)
        let session = try await custodian.acquireSession()
        try await custodian.requireCurrentReportingSession(session, binding: binding)
        let ack = try await custodian.reconcileScriptReplayBootstrap(
            using: ScriptReplayBootstrapPortAdapter(transport: transport)
        )
        guard ack.authority.origin == binding.origin, ack.authority.instanceID == binding.instanceID,
              ack.authority.deviceID == binding.deviceID else { throw ScriptReplayBootstrapError.refused }
        let signingKey = try await keyProvider.loadOrCreateSigningKey()
        let key = try await signingKey.publicKeyX963()
        try await custodian.requireCurrentReportingSession(session, binding: binding)
        let ready = try disk.withScriptBootstrapBinding(verifyingWith: key) { current, directory in
            guard current == binding else { throw ScriptReplayBootstrapError.retry }
            let identity = try ManagedScriptLedgerIdentity(
                origin: binding.origin, instanceID: binding.instanceID, deviceID: binding.deviceID
            )
            let ledger = DarwinManagedScriptRunLedger(
                directory: directory, binding: identity, expectedPublicationID: ack.publicationID
            )
            try ledger.validateExisting()
            return Ready(
                ledger: ledger, workspace: directory + "/managed-script-workspaces", binding: binding,
                publicKey: key, transport: transport, credential: session, custodian: custodian
            )
        }
        try await ready.retryPending(gate: gate)
        return ready
    }

    func run(original: Data, ready: Ready) async throws {
        try await custodian.requireCurrentReportingSession(ready.credential, binding: ready.binding)
        let bounds = ManagedScriptManifestLimits.pinned.admin
        guard let limits = ManagedScriptLimits(
            bodyBytes: bounds.bodyBytes.upperBound, outputBytes: bounds.outputBytesPerStream.upperBound,
            timeoutSeconds: bounds.timeoutMilliseconds.upperBound / 1000
        ) else { throw ManagedScriptPolicyError.invalidManifest }
        let authority = ManagedScriptOnlineAuthority(
            original: original, instanceID: ready.binding.instanceID, deviceID: ready.binding.deviceID, now: now
        ) {
            guard try bindingStore.read(verifyingWith: ready.publicKey) == ready.binding else {
                throw ScriptReplayBootstrapError.refused
            }
            try ready.checkSession()
        }
        let plan = ManagedScriptRunPlan(
            authority: authority, ledger: ready.ledger,
            runner: MacOSManagedScriptRunner(workspaceRoot: ready.workspace, limits: limits), now: now
        )
        try await ManagedScriptContainmentAdapter(
            invocationGate: gate, coordinator: coordinator, plan: plan
        ).runAndDeliver { body in
            try await ready.send(body)
        }
    }
}
