import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMReportingTransport
import Foundation

struct HomebrewRemotePolicyConvergenceRefresher: HomebrewRemotePolicyConvergenceRefreshing {
    let refreshOnline: @Sendable (DeviceSessionCredential?) async throws -> (acceptance: PolicyTrustAcceptance, original: Data?)
    let policyProvider: any HomebrewPolicyEnforcementContextProviding
    let scripts: ScriptPolicyConvergence
    let upgradeSafetyDrainer: any HomebrewRemoteUpgradeSafetyDraining
    let logger: any BrewMDMEndpointLogging
    var tapTrust: ManagedTapTrustConvergence?
    /// Exchanges work and results with the root script runner. False when the policy's scripts must
    /// not run in this cycle.
    var scriptWork: (@Sendable () async -> Bool)?

    func refresh() async {
        // Failed evidence delivery must not block ordinary enforcement or authorise cached work.
        let ready = try? await scripts.prepare()
        let online = try? await refreshOnline(ready?.credential)
        // Script work does not depend on the policy, so a refused policy does not hold it back.
        let policyScriptsMayRun = await scriptWork?() ?? true
        guard let online else { return }
        if online.acceptance == .accepted {
            if let policy = try? await policyProvider.enforcementContext() {
                await upgradeSafetyDrainer.syncPolicy(policy)
            }
            logger.record(.init(component: .daemon, event: .policyConverged))
        }
        // Also for an unchanged policy: a tap's remote may have changed, or an
        // earlier attempt or report may still be waiting.
        await tapTrust?.converge()
        if policyScriptsMayRun, let ready, let original = online.original {
            try? await scripts.run(original: original, ready: ready)
        }
    }
}

/// A readiness decision lasts only for the current convergence cycle. The
/// publication and outstanding evidence survive session and process changes.
struct ScriptPolicyConvergence: Sendable {
    let custodian: BrewMDMEnrollmentCustodian
    let bindingStore: any BrewMDMEnrollmentBindingStoring
    let keyProvider: any DeviceIdentityKeyProvider
    let gate: any HomebrewContainmentInvocationGating
    let coordinator: HomebrewContainmentCoordinator
    let now: @Sendable () -> UInt64
    var activityChanged: @Sendable (Bool) -> Void = { _ in }
    var makeTransport: @Sendable (URL) throws -> URLSessionAgentHTTPTransport = { try URLSessionAgentHTTPTransport(baseOrigin: $0) }

    struct Ready: Sendable {
        let admission: ScriptPolicyAdmission
        let binding: BrewMDMEnrollmentBinding
        let publicKey: Data
        let transport: URLSessionAgentHTTPTransport
        let credential: DeviceSessionCredential
        let custodian: BrewMDMEnrollmentCustodian
        let checkSession: @Sendable () throws -> Void

        init(directory: String, publicationID: String, binding: BrewMDMEnrollmentBinding,
             publicKey: Data, transport: URLSessionAgentHTTPTransport, credential: DeviceSessionCredential,
             custodian: BrewMDMEnrollmentCustodian) throws {
            admission = try ScriptPolicyAdmission(
                directory: directory, origin: binding.origin, instanceID: binding.instanceID,
                deviceID: binding.deviceID, publicationID: publicationID
            )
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
            try await admission.retryPending(gate: gate) { try await send($0) }
        }

        func send(_ body: Data) async throws {
            try await custodian.requireCurrentReportingSession(credential, binding: binding)
            let result = try admission.resultIdentity(body)
            do {
                try await transport.submitScriptResult(
                    body, origin: binding.origin, runID: result.runID, bodyLimit: result.maximumBytes,
                    credential: credential
                )
            } catch ScriptResultSubmissionError.rejected {
                throw ScriptResultRejected()
            }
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
            return try Ready(
                directory: directory, publicationID: ack.publicationID, binding: binding,
                publicKey: key, transport: transport, credential: session, custodian: custodian
            )
        }
        try await ready.retryPending(gate: gate)
        return ready
    }

    func run(original: Data, ready: Ready) async throws {
        try await custodian.requireCurrentReportingSession(ready.credential, binding: ready.binding)
        try await ready.admission.apply(
            onlineResponse: original, containment: (gate, coordinator), now: now,
            activityChanged: activityChanged,
            checkBinding: {
                guard try bindingStore.read(verifyingWith: ready.publicKey) == ready.binding else {
                    throw ScriptReplayBootstrapError.refused
                }
                try ready.checkSession()
            }, send: { try await ready.send($0) }
        )
    }
}
