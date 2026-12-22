import BrewMDMDeviceIdentity
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMReportingTransport
import Foundation

/// Applies the accepted policy's managed taps after an online refresh, then
/// reports what Homebrew read back. A policy without the list withdraws
/// everything BrewMDM added and reports nothing.
struct ManagedTapTrustConvergence: Sendable {
    struct Accepted: Equatable, Sendable {
        let enrolment: D8EnrolmentBinding
        let policy: VerifiedPolicyLastKnownGood
    }

    let accepted: @Sendable () async throws -> Accepted
    let reconcile: @Sendable ([TapTrustEntryV1]) async -> ManagedTapTrustOutcome
    let deliver: @Sendable (TapTrustApplicationReportV2) async throws -> Void
    let discard: @Sendable () -> Void
    let now: @Sendable () -> UInt64

    func converge() async {
        guard let started = try? await accepted() else { return }
        let outcome = await reconcile(started.policy.tapTrust ?? [])
        guard let entries = started.policy.tapTrust else { return discard() }
        do {
            // The report speaks for one policy and one enrolment. If either has
            // changed while Homebrew ran, the next cycle reports instead.
            let current = try await accepted()
            guard current == started, let report = try makeReport(outcome, entries, started, current: current) else { return }
            try await deliver(report)
        } catch {
            return
        }
    }

    private func makeReport(
        _ outcome: ManagedTapTrustOutcome, _ entries: [TapTrustEntryV1], _ started: Accepted, current: Accepted
    ) throws -> TapTrustApplicationReportV2? {
        guard let standing = try started.policy.standingPolicy(
            original: started.enrolment, current: current.enrolment
        ) else { return nil }
        let rows: [TapTrustReportRowV2]?
        switch outcome {
        case .deferred: return nil
        case .unavailable: rows = nil
        case .verified(let identities):
            // One row for each signed entry, in signed order.
            let signed = try TapTrustReportCodecV2.repairRows(
                for: standing, independentlyVerifiedCurrent: current.enrolment
            )
            rows = zip(entries, signed).filter { identities.contains($0.0.identity) }.map(\.1)
        }
        let observedAt = now()
        let report = TapTrustApplicationReportV2(
            instanceId: standing.instanceId, deviceId: standing.deviceId, policyIdentity: standing.identity,
            observedAt: observedAt, state: rows == nil ? .unavailable : .verified, appliedTaps: rows
        )
        try TapTrustReportCodecV2.verifyBinding(
            report, issued: standing, independentlyVerifiedCurrent: current.enrolment, receivedAt: observedAt
        )
        return report
    }
}

extension D8EnrolmentBinding {
    /// This Mac's current enrolment, for local comparison only. The device key
    /// changes with every enrolment, so its identifier stands for both the
    /// enrolment and its authentication generation. The pair the server keeps
    /// never reaches the Mac, which proves it through its session instead.
    init(_ binding: BrewMDMEnrollmentBinding) {
        self.init(
            instanceId: binding.instanceID, deviceId: binding.deviceID,
            enrolmentId: binding.keyID, authenticationGeneration: binding.keyID
        )
    }
}
