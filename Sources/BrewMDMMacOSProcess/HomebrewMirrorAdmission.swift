import BrewMDMProtocol
import Foundation
import Synchronization

// Mirror admission for remote formula operations. Its decisions can be
// exercised without launching Homebrew.

/// The answer to the device's mirror assignment request.
package enum HomebrewMirrorAssignmentFetch: Equatable, Sendable {
    /// The exact assignment bytes the control plane serves for this device.
    case assignment(Data)
    /// The device has no current assignment (204).
    case none
}

/// The answer to an offer request.
package enum HomebrewMirrorOfferAnswer: Equatable, Sendable {
    case offer(Data)
    /// The control plane answered and no object is admissible (409).
    case refused
}

/// The answer to an admission request.
package enum HomebrewMirrorAdmissionAnswer: Equatable, Sendable {
    case grant(HomebrewMirrorArtefactAdmissionGrantV1)
    case refused
}

/// Authenticated agent routes used by mirror admission. Every method throws
/// when no answer was obtained; the gate turns that into "unavailable".
package protocol HomebrewMirrorAdmissionTransporting: Sendable {
    func fetchMirrorAssignment() async throws -> HomebrewMirrorAssignmentFetch
    func sendMirrorAssignmentReceipt(_ body: Data) async throws
    func sendMirrorEffectiveReport(_ body: Data) async throws
    func requestMirrorArtefactOffer(_ body: Data) async throws -> HomebrewMirrorOfferAnswer
    func requestMirrorArtefactAdmission(_ body: Data) async throws -> HomebrewMirrorAdmissionAnswer
}

/// Homebrew's own formula metadata, read under one exact mirror boundary.
package protocol HomebrewMirrorFormulaMetadataReading: Sendable {
    /// The stdout of `brew info --json=v2 --formula <identity>`, run only
    /// under `boundary`. Throws when no answer was obtained.
    func formulaMetadata(
        for target: HomebrewPackageReferenceV1,
        under boundary: HomebrewMirrorNetworkBoundary
    ) async throws -> Data
}

/// The bottle Homebrew pours for one formula on this Mac, from its own
/// `brew info --json=v2` metadata.
///
/// Homebrew picks the bottle for the Mac's exact tag, else the `all` bottle
/// (Library/Homebrew/utils/bottles.rb `Collector#find_matching_tag`), and
/// verifies the downloaded file against that entry's SHA-256. Its macOS-only
/// fallback to an older release's bottle is not reproduced: the control plane
/// materialises only the exact tag or `all` for a requested tag, so an offer
/// can never be admitted for that fallback, and the agent does not guess one.
package enum HomebrewMirrorBottleSelection {
    package struct UnreadableMetadata: Error, Equatable {}

    /// The SHA-256 of the bottle Homebrew would pour for `target` with
    /// `bottleTag`, or nil when it would pour no bottle of that formula. Throws
    /// when the metadata is not one formula's `brew info --json=v2` output.
    package static func sha256(
        metadata: Data,
        target: HomebrewPackageReferenceV1,
        bottleTag: String
    ) throws -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any],
              let formulae = root["formulae"] as? [Any],
              let casks = root["casks"] as? [Any], casks.isEmpty,
              formulae.count == 1,
              let formula = formulae[0] as? [String: Any],
              let tap = formula["tap"] as? String,
              let name = formula["name"] as? String
        else { throw UnreadableMetadata() }
        // The identity is the tap and the name: Homebrew reports `full_name`
        // bare for its own taps. Another formula (a rename or an alias) is not
        // the offered object.
        guard tap + "/" + name == target.identity else { return nil }
        guard let bottle = formula["bottle"] as? [String: Any],
              let stable = bottle["stable"] as? [String: Any],
              let files = stable["files"] as? [String: Any],
              let file = (files[bottleTag] ?? files["all"]) as? [String: Any]
        else { return nil }
        guard let sha256 = file["sha256"] as? String,
              sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
        else { throw UnreadableMetadata() }
        return sha256
    }
}

/// The instance and device the agent is enrolled as.
package struct HomebrewMirrorEndpointIdentity: Equatable, Sendable {
    package let instanceID: String
    package let deviceID: String

    package init(instanceID: String, deviceID: String) {
        self.instanceID = instanceID
        self.deviceID = deviceID
    }
}

/// The durable mirror assignment state. Event bodies are kept so a retry
/// resends byte-identical bodies with the same event UUIDs.
package struct HomebrewMirrorAssignmentRecord: Codable, Equatable, Sendable {
    /// The highest assignment revision ever accepted, per control-plane
    /// instance; never lowered. A device enrolled into another instance starts
    /// a new watermark rather than inheriting the old one.
    package var highestRevisions: [String: UInt64]
    /// The exact bytes of the retained, selected assignment, or nil.
    package var assignment: Data?
    package var receiptBody: Data?
    package var receiptDelivered: Bool
    package var selectedBody: Data?
    package var selectedDelivered: Bool
    /// The cleared report for the last assignment that was withdrawn.
    package var clearedBody: Data?
    package var clearedDelivered: Bool
    // Only one package offer can be active in the worker's journal. Keep its
    // mirror requirement in this existing store before any brew run.
    fileprivate var mirrorRequiredOfferDigest: String?

    package init(
        highestRevisions: [String: UInt64] = [:],
        assignment: Data? = nil,
        receiptBody: Data? = nil,
        receiptDelivered: Bool = false,
        selectedBody: Data? = nil,
        selectedDelivered: Bool = false,
        clearedBody: Data? = nil,
        clearedDelivered: Bool = false
    ) {
        self.highestRevisions = highestRevisions
        self.assignment = assignment
        self.receiptBody = receiptBody
        self.receiptDelivered = receiptDelivered
        self.selectedBody = selectedBody
        self.selectedDelivered = selectedDelivered
        self.clearedBody = clearedBody
        self.clearedDelivered = clearedDelivered
    }
}

package protocol HomebrewMirrorAssignmentPersisting: Sendable {
    /// Nil when nothing was ever stored; throws when stored state is unreadable.
    func load() throws -> HomebrewMirrorAssignmentRecord?
    func save(_ record: HomebrewMirrorAssignmentRecord) throws
}

/// What the operation is, in the terms admission needs.
package struct HomebrewMirrorAdmissionRequest: Equatable, Sendable {
    package let operationID: String
    package let deliveryAttemptID: String
    package let offerDigest: String
    package let operation: HomebrewPolicyOperationV1
    package let target: HomebrewPackageReferenceV1

    package init(
        operationID: String,
        deliveryAttemptID: String,
        offerDigest: String,
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) {
        self.operationID = operationID
        self.deliveryAttemptID = deliveryAttemptID
        self.offerDigest = offerDigest
        self.operation = operation
        self.target = target
    }

    fileprivate var requiresFormulaAdmission: Bool {
        target.kind == .formula && (operation == .install || operation == .upgrade)
    }
}

package enum HomebrewMirrorAdmissionDecision: Equatable, Sendable {
    /// No mirror applies: the operation runs exactly as before.
    case noMirror
    /// Admitted under this exact assignment, including its cache scope.
    case admitted(HomebrewVerifiedMirrorAdmission)
    /// The control plane refused, or its offer did not match this device.
    case refused
    /// No answer could be obtained; the operation must not fall back upstream.
    case unavailable
}

package enum HomebrewMirrorLaunchRefusal: String, Error, Equatable, Sendable {
    case refused = "mirror-admission-refused"
    case unavailable = "mirror-admission-unavailable"
}

/// Reads the checked enrolment and active policy root again on each invocation.
/// It is synchronous so no task may suspend between the final check and spawn.
package typealias HomebrewMirrorPinnedTrustReader = @Sendable () throws -> PolicyPinnedTrustV2

/// One in-memory launch authority. A boundary alone confines traffic but does
/// not authorise a mutation. Never write this value to the operation journal.
package struct HomebrewVerifiedMirrorAdmission: Equatable, Sendable {
    package let boundary: HomebrewMirrorNetworkBoundary
    private let request: HomebrewMirrorAdmissionRequest
    private let offer: HomebrewMirrorArtefactAdmissionV1
    private let grant: HomebrewMirrorArtefactAdmissionGrantV1
    private let checkCurrent: @Sendable () throws -> Void
    private let nowAtLaunch: @Sendable () throws -> UInt64

    fileprivate init(
        boundary: HomebrewMirrorNetworkBoundary,
        request: HomebrewMirrorAdmissionRequest,
        offer: HomebrewMirrorArtefactAdmissionV1,
        grant: HomebrewMirrorArtefactAdmissionGrantV1,
        nowAtLaunch: @escaping @Sendable () throws -> UInt64,
        checkCurrent: @escaping @Sendable () throws -> Void
    ) throws {
        try checkCurrent()
        self.boundary = boundary
        self.request = request
        self.offer = offer
        self.grant = grant
        self.checkCurrent = checkCurrent
        self.nowAtLaunch = nowAtLaunch
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.boundary == rhs.boundary && lhs.request == rhs.request && lhs.offer == rhs.offer && lhs.grant == rhs.grant
    }

    /// The policy lock may have waited for publication. Recheck expiry with
    /// the locked trust, without recursively opening the policy store.
    func revalidateAtSpawn(pinned: PolicyPinnedTrustV2) throws {
        let seconds = try nowAtLaunch()
        guard (try? HomebrewMirrorArtefactAdmissionGrantProtocolV1.verify(
            grant, pinned: pinned, nowUnixSeconds: seconds
        )) == true else { throw HomebrewMirrorLaunchRefusal.refused }
    }

    func revalidate(for request: HomebrewMirrorAdmissionRequest) throws {
        guard self.request == request else { throw HomebrewMirrorLaunchRefusal.refused }
        try checkCurrent()
    }

    func revalidate(operation: HomebrewPolicyOperationV1, target: HomebrewPackageReferenceV1) throws {
        guard request.operation == operation, request.target == target else { throw HomebrewMirrorLaunchRefusal.refused }
        try checkCurrent()
    }
}

/// Process-local high-water mark. A wall-clock correction cannot revive a grant
/// after we have observed its expiry; no authority or clock is restored on restart.
private final class HomebrewMirrorGrantClock: Sendable {
    private let highest = Mutex<UInt64>(0)
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date) { self.now = now }

    func observe() throws -> UInt64 {
        try highest.withLock { highest in
            let seconds = now().timeIntervalSince1970.rounded(.down)
            guard seconds.isFinite, seconds >= 0 else { throw HomebrewMirrorLaunchRefusal.unavailable }
            let ceiling = Double(HomebrewMirrorArtefactAdmissionGrantLimitsV1.maximumTimestampSeconds)
            // There are no grants valid at or past this ceiling, even after a rollback.
            highest = max(highest, UInt64(min(seconds, ceiling)))
            return highest
        }
    }
}

package protocol HomebrewMirrorAdmitting: Sendable {
    func admit(_ request: HomebrewMirrorAdmissionRequest) async -> HomebrewMirrorAdmissionDecision
    /// Whether a scheduled or local operation, which has no operation tuple to
    /// admit, may run. False while a mirror assignment is selected.
    func localOperationPermitted(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async -> Bool
    /// The network boundary every brew child of an operation must run under,
    /// read from durable state. A remote operation converges the device's
    /// assignment first (`converging`), so its prediction already runs under
    /// a newly assigned mirror rather than the public API.
    func networkBoundary(converging: Bool) async -> HomebrewNetworkBoundary
    func networkBoundary(for request: HomebrewMirrorAdmissionRequest) async -> HomebrewNetworkBoundary
    /// Reconcile a deferred withdrawal only after the exact offer is durably refused.
    func completeWithdrawalAfterRefusal(for request: HomebrewMirrorAdmissionRequest) async
}

extension HomebrewMirrorAdmitting {
    package func networkBoundary(for _: HomebrewMirrorAdmissionRequest) async -> HomebrewNetworkBoundary {
        await networkBoundary(converging: true)
    }

    package func completeWithdrawalAfterRefusal(for _: HomebrewMirrorAdmissionRequest) async {}
}

/// The admission used where no mirror plumbing is wired: nothing changes.
package struct NoHomebrewMirrorAdmission: HomebrewMirrorAdmitting {
    package init() {}
    package func admit(_: HomebrewMirrorAdmissionRequest) async -> HomebrewMirrorAdmissionDecision { .noMirror }
    package func localOperationPermitted(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) async -> Bool { true }
    package func networkBoundary(converging _: Bool) async -> HomebrewNetworkBoundary { .publicDefault }
}

/// Homebrew's bottle tag for this Mac, from a closed table of Homebrew's
/// macOS release symbols (`MacOSVersion::RELEASES`, macOS 27 is
/// `golden_gate`). An unknown macOS release has no tag, which makes mirror
/// admission unavailable rather than guessing an object.
package enum HomebrewBottleTag {
    private static let releaseNames: [Int: String] = [
        13: "ventura", 14: "sonoma", 15: "sequoia", 26: "tahoe", 27: "golden_gate",
    ]

    package static func tag(macOSMajorVersion: Int, arm64: Bool) -> String? {
        guard let name = releaseNames[macOSMajorVersion] else { return nil }
        return arm64 ? "arm64_" + name : name
    }

    package static func current() -> String? {
        #if arch(arm64)
        let arm64 = true
        #else
        let arm64 = false
        #endif
        return tag(macOSMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, arm64: arm64)
    }
}

/// The durable-state mirror guard for scheduled and local runs. Those runs
/// have no operation tuple the control plane could admit, so while a mirror
/// assignment is selected they refuse formula installs and upgrades instead
/// of letting Homebrew fetch upstream. It reads the daemon's stored state
/// only and makes no network call.
package struct HomebrewMirrorLocalGuard: HomebrewMirrorAdmitting {
    private let store: any HomebrewMirrorAssignmentPersisting

    package init(store: any HomebrewMirrorAssignmentPersisting) {
        self.store = store
    }

    package func admit(_ request: HomebrewMirrorAdmissionRequest) async -> HomebrewMirrorAdmissionDecision {
        // A remote operation never reaches this guard; refuse rather than
        // launch without admission if one ever does.
        Self.permitted(store: store, operation: request.operation, target: request.target)
            ? .noMirror : .unavailable
    }

    package func localOperationPermitted(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async -> Bool {
        Self.permitted(store: store, operation: operation, target: target)
    }

    package func networkBoundary(converging _: Bool) async -> HomebrewNetworkBoundary {
        StoredHomebrewNetworkBoundary(store: store).resolve()
    }

    /// True unless a formula install or upgrade would run while a mirror
    /// assignment is retained. Unreadable state fails closed; no stored state
    /// means no mirror.
    static func permitted(
        store: any HomebrewMirrorAssignmentPersisting,
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) -> Bool {
        guard target.kind == .formula, operation == .install || operation == .upgrade else { return true }
        do {
            return try store.load()?.assignment == nil
        } catch {
            return false
        }
    }
}

/// Converges the device's mirror assignment and admits remote formula
/// installs and upgrades against it. With no current assignment nothing
/// changes. With one, the operation runs only after the control plane
/// admitted the exact object, and only with the mirror environment.
package actor HomebrewMirrorAdmissionGate: HomebrewMirrorAdmitting {
    package static let apiDomainName = HomebrewMirrorNetworkBoundary.apiDomainName
    package static let artifactDomainName = HomebrewMirrorNetworkBoundary.artifactDomainName
    package static let artifactDomainNoFallbackName = HomebrewMirrorNetworkBoundary.artifactDomainNoFallbackName

    private let transport: any HomebrewMirrorAdmissionTransporting
    private let store: any HomebrewMirrorAssignmentPersisting
    private let formulaMetadata: any HomebrewMirrorFormulaMetadataReading
    private let identity: @Sendable () async throws -> HomebrewMirrorEndpointIdentity
    private let trustReader: @Sendable () async throws -> HomebrewMirrorPinnedTrustReader
    private let grantClock: HomebrewMirrorGrantClock
    private let bottleTag: @Sendable () -> String?
    private let now: @Sendable () -> Date
    private let newEventID: @Sendable () -> String
    private var deferredWithdrawalOfferDigest: String?

    package init(
        transport: any HomebrewMirrorAdmissionTransporting,
        store: any HomebrewMirrorAssignmentPersisting,
        formulaMetadata: any HomebrewMirrorFormulaMetadataReading,
        identity: @escaping @Sendable () async throws -> HomebrewMirrorEndpointIdentity,
        trustReader: @escaping @Sendable () async throws -> HomebrewMirrorPinnedTrustReader,
        bottleTag: @escaping @Sendable () -> String? = { HomebrewBottleTag.current() },
        now: @escaping @Sendable () -> Date = { Date() },
        newEventID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.transport = transport
        self.store = store
        self.formulaMetadata = formulaMetadata
        self.identity = identity
        self.trustReader = trustReader
        self.grantClock = HomebrewMirrorGrantClock(now: now)
        self.bottleTag = bottleTag
        self.now = now
        self.newEventID = newEventID
    }

    private enum Convergence {
        case none
        case selected(raw: Data, assignment: HomebrewMirrorAssignmentV1, delivered: Bool)
        case withdrawalDeferred
        case unavailable
    }

    package func admit(_ request: HomebrewMirrorAdmissionRequest) async -> HomebrewMirrorAdmissionDecision {
        // Cut 1 is formula-only and uninstall fetches nothing: those run as before.
        guard request.requiresFormulaAdmission else { return .noMirror }
        // Observe clock advances even on attempts that fail before the grant arrives.
        _ = try? grantClock.observe()
        let endpoint: HomebrewMirrorEndpointIdentity
        do { endpoint = try await identity() } catch { return .unavailable }
        let selected: (raw: Data, assignment: HomebrewMirrorAssignmentV1)
        switch await converge(endpoint, offerDigest: request.offerDigest) {
        case .none:
            return .noMirror
        case .withdrawalDeferred, .unavailable:
            return .unavailable
        case .selected(let raw, let assignment, let delivered):
            // The control plane admits only against a selected projection.
            guard delivered else { return .unavailable }
            selected = (raw, assignment)
        }
        guard let tag = bottleTag() else { return .unavailable }
        let offerRequest = HomebrewMirrorArtefactOfferRequestV1(
            schemaId: HomebrewMirrorArtefactAdmissionV1Schema.offerRequestID,
            protocolVersion: HomebrewMirrorArtefactAdmissionLimitsV1.protocolVersion,
            operationId: request.operationID,
            deliveryAttemptId: request.deliveryAttemptID,
            offerDigest: request.offerDigest,
            bottleTag: tag
        )
        let offerBody: Data
        do { offerBody = try HomebrewMirrorArtefactAdmissionProtocolV1.encode(offerRequest) } catch { return .unavailable }
        let offerBytes: Data
        do {
            switch try await transport.requestMirrorArtefactOffer(offerBody) {
            case .refused: return .refused
            case .offer(let bytes): offerBytes = bytes
            }
        } catch {
            return .unavailable
        }
        let offer: HomebrewMirrorArtefactAdmissionV1
        do { offer = try HomebrewMirrorArtefactAdmissionProtocolV1.decodeAdmission(offerBytes) } catch { return .unavailable }
        let configuration = selected.assignment.configuration
        // The offer must be for this operation, this object and this device's
        // own selected assignment, under the configured artefact base.
        guard HomebrewMirrorArtefactAdmissionProtocolV1.answers(offerRequest, with: offer),
              offer.formulaName == request.target.identity,
              offer.assignmentId == selected.assignment.assignmentId,
              offer.assignmentRevision == selected.assignment.assignmentRevision,
              offer.assignmentDigest == HomebrewMirrorAssignmentProtocolV1.assignmentDigest(selected.raw),
              offer.materialisationPlanId == selected.assignment.materialisationPlanId,
              offer.materialisationPlanDigest == selected.assignment.materialisationPlanDigest,
              offer.mirrorUrl.hasPrefix(configuration.artifactBaseURL + "/")
        else { return .refused }
        // The same projection every brew child of the operation runs under.
        guard let boundary = HomebrewMirrorNetworkBoundary(assignment: selected.raw) else { return .unavailable }
        // The offer names one object by digest, but Homebrew pours the bottle
        // its own metadata selects and verifies against that metadata. Read it
        // under this exact assignment, from the cache the launch will read, and
        // admit only when it is the offered object; otherwise the install could
        // pour a different artefact from the same mirror.
        do {
            let metadata = try await formulaMetadata.formulaMetadata(for: request.target, under: boundary)
            guard try HomebrewMirrorBottleSelection.sha256(
                metadata: metadata, target: request.target, bottleTag: tag
            ) == offer.artefactSha256 else { return .refused }
        } catch {
            return .unavailable
        }
        return await admitGrant(
            offer: (offer, offerBytes), assignment: selected.raw,
            boundary: boundary, endpoint: endpoint, request: request
        )
    }

    private func admitGrant(
        offer: (value: HomebrewMirrorArtefactAdmissionV1, raw: Data),
        assignment: Data,
        boundary: HomebrewMirrorNetworkBoundary,
        endpoint: HomebrewMirrorEndpointIdentity,
        request: HomebrewMirrorAdmissionRequest
    ) async -> HomebrewMirrorAdmissionDecision {
        let grant: HomebrewMirrorArtefactAdmissionGrantV1
        do {
            switch try await transport.requestMirrorArtefactAdmission(offer.raw) {
            case .refused: return .refused
            case .grant(let value): grant = value
            }
        } catch {
            return .unavailable
        }
        guard Self.grant(grant, answers: offer.value, request: request) else { return .refused }
        let readTrust: HomebrewMirrorPinnedTrustReader
        do { readTrust = try await trustReader() } catch { return .unavailable }
        let clock = grantClock
        let store = self.store
        do {
            return try .admitted(HomebrewVerifiedMirrorAdmission(
                boundary: boundary, request: request, offer: offer.value, grant: grant,
                nowAtLaunch: { try clock.observe() },
                checkCurrent: {
                    _ = try clock.observe()
                    let pinned: PolicyPinnedTrustV2
                    let retained: HomebrewMirrorAssignmentRecord?
                    do {
                        pinned = try readTrust()
                        retained = try store.load()
                    } catch {
                        throw HomebrewMirrorLaunchRefusal.unavailable
                    }
                    guard pinned.instanceId == endpoint.instanceID, pinned.deviceId == endpoint.deviceID,
                          retained?.assignment == assignment, retained?.selectedDelivered == true,
                          retained?.receiptDelivered == true
                    else { throw HomebrewMirrorLaunchRefusal.refused }
                    let seconds = try clock.observe()
                    guard (try? HomebrewMirrorArtefactAdmissionGrantProtocolV1.verify(
                        grant, pinned: pinned, nowUnixSeconds: seconds
                    )) == true else { throw HomebrewMirrorLaunchRefusal.refused }
                }
            ))
        } catch HomebrewMirrorLaunchRefusal.refused {
            return .refused
        } catch {
            return .unavailable
        }
    }

    private static func grant(
        _ grant: HomebrewMirrorArtefactAdmissionGrantV1,
        answers offer: HomebrewMirrorArtefactAdmissionV1,
        request: HomebrewMirrorAdmissionRequest
    ) -> Bool {
        grant.operationId == request.operationID
            && grant.deliveryAttemptId == request.deliveryAttemptID
            && grant.offerDigest == request.offerDigest
            && grant.operation == request.operation.rawValue
            && grant.materialisationJobId == offer.materialisationJobId
            && grant.materialisationJobDigest == offer.materialisationJobDigest
            && grant.assignmentId == offer.assignmentId
            && grant.assignmentRevision == offer.assignmentRevision
            && grant.assignmentDigest == offer.assignmentDigest
            && grant.materialisationPlanId == offer.materialisationPlanId
            && grant.materialisationPlanDigest == offer.materialisationPlanDigest
            && grant.formulaName == offer.formulaName
            && grant.bottleTag == offer.bottleTag
            && grant.artefactSha256 == offer.artefactSha256
            && grant.mirrorUrl == offer.mirrorUrl
    }

    package func localOperationPermitted(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async -> Bool {
        HomebrewMirrorLocalGuard.permitted(store: store, operation: operation, target: target)
    }

    package func networkBoundary(converging: Bool) async -> HomebrewNetworkBoundary {
        guard converging else { return StoredHomebrewNetworkBoundary(store: store).resolve() }
        return await convergedNetworkBoundary(offerDigest: nil)
    }

    package func networkBoundary(for request: HomebrewMirrorAdmissionRequest) async -> HomebrewNetworkBoundary {
        let digest = request.requiresFormulaAdmission ? request.offerDigest : nil
        let boundary = await convergedNetworkBoundary(offerDigest: digest)
        guard let digest, case .mirror = boundary else { return boundary }
        do {
            guard var record = try store.load(), record.assignment != nil else { return .unavailable }
            if record.mirrorRequiredOfferDigest != digest {
                record.mirrorRequiredOfferDigest = digest
                try store.save(record)
            }
        } catch {
            return .unavailable
        }
        return boundary
    }

    package func completeWithdrawalAfterRefusal(for request: HomebrewMirrorAdmissionRequest) async {
        guard deferredWithdrawalOfferDigest == request.offerDigest else { return }
        deferredWithdrawalOfferDigest = nil
        // Ask again before clearing: the assignment may have changed while the
        // failure was being persisted. No offer is being executed now.
        _ = await convergedNetworkBoundary(offerDigest: nil)
    }

    private func convergedNetworkBoundary(offerDigest: String?) async -> HomebrewNetworkBoundary {
        // A remote operation runs public Homebrew only on a confirmed "no
        // assignment" answer. When the device cannot tell (its identity or
        // the assignment route is unavailable, or the answer is refused) it
        // stays confined to the assignment it retains, and with none retained
        // no brew run may start: the state reads and prediction would
        // otherwise reach the public API before admission could refuse.
        let converged: Convergence
        if let endpoint = try? await identity() {
            converged = await converge(endpoint, offerDigest: offerDigest)
        } else {
            converged = .unavailable
        }
        switch converged {
        case .none: return .publicDefault
        case .withdrawalDeferred: return .unavailable
        case .selected, .unavailable:
            let retained = StoredHomebrewNetworkBoundary(store: store).resolve()
            return retained == .publicDefault ? .unavailable : retained
        }
    }

    // MARK: Assignment convergence

    private func converge(_ endpoint: HomebrewMirrorEndpointIdentity, offerDigest: String?) async -> Convergence {
        var record: HomebrewMirrorAssignmentRecord
        do { record = try store.load() ?? HomebrewMirrorAssignmentRecord() } catch { return .unavailable }
        let fetched: HomebrewMirrorAssignmentFetch?
        do { fetched = try await transport.fetchMirrorAssignment() } catch { fetched = nil }
        switch fetched {
        case nil:
            // No answer: keep the last durable state. A selected assignment
            // still requires admission. With none stored the device cannot
            // know whether a mirror applies, and only an explicit 204 means
            // "no mirror", so it fails closed rather than fetching upstream.
            guard record.assignment != nil else { return .unavailable }
        case .some(.none):
            if let offerDigest, record.mirrorRequiredOfferDigest == offerDigest {
                // Recovery sees the same requirement and refuses before state
                // reads or prediction, even if the first refusal did not stick.
                deferredWithdrawalOfferDigest = offerDigest
                return .withdrawalDeferred
            }
            if record.assignment != nil {
                do { record = try clear(record, endpoint) } catch { return .unavailable }
            }
            await deliverPending(&record)
            return .none
        case .some(.assignment(let raw)):
            do { record = try accept(raw, into: record, endpoint) } catch { return .unavailable }
        }
        await deliverPending(&record)
        guard let raw = record.assignment else { return .none }
        guard let assignment = try? HomebrewMirrorAssignmentProtocolV1.decodeAssignment(raw),
              assignment.instanceId == endpoint.instanceID
        else { return .unavailable }
        return .selected(raw: raw, assignment: assignment, delivered: record.receiptDelivered && record.selectedDelivered)
    }

    private enum ConvergenceError: Error {
        case refused
    }

    /// Retains and selects a strictly decoded assignment for this instance,
    /// advancing only to a higher revision. An equal revision must be
    /// byte-identical; a lower or different equal one is refused.
    private func accept(
        _ raw: Data,
        into record: HomebrewMirrorAssignmentRecord,
        _ endpoint: HomebrewMirrorEndpointIdentity
    ) throws -> HomebrewMirrorAssignmentRecord {
        let assignment = try HomebrewMirrorAssignmentProtocolV1.decodeAssignment(raw)
        guard assignment.instanceId == endpoint.instanceID else { throw ConvergenceError.refused }
        let watermark = record.highestRevisions[endpoint.instanceID] ?? 0
        if assignment.assignmentRevision == watermark {
            guard let current = record.assignment, current == raw else { throw ConvergenceError.refused }
            return record
        }
        guard assignment.assignmentRevision > watermark else { throw ConvergenceError.refused }
        let digest = HomebrewMirrorAssignmentProtocolV1.assignmentDigest(raw)
        let timestamp = Self.timestamp(now())
        let receipt = HomebrewMirrorAssignmentReceiptV1(
            schemaId: HomebrewMirrorAssignmentV1Schema.receiptID,
            protocolVersion: HomebrewMirrorAssignmentLimitsV1.protocolVersion,
            receiptId: newEventID(),
            instanceId: endpoint.instanceID,
            deviceId: endpoint.deviceID,
            assignmentId: assignment.assignmentId,
            assignmentRevision: assignment.assignmentRevision,
            materialisationPlanId: assignment.materialisationPlanId,
            materialisationPlanDigest: assignment.materialisationPlanDigest,
            assignmentDigest: digest,
            retainedAt: timestamp
        )
        let selected = HomebrewMirrorEffectiveReportV1(
            schemaId: HomebrewMirrorAssignmentV1Schema.effectiveReportID,
            protocolVersion: HomebrewMirrorAssignmentLimitsV1.protocolVersion,
            reportId: newEventID(),
            instanceId: endpoint.instanceID,
            deviceId: endpoint.deviceID,
            effectiveState: .selected,
            assignmentId: assignment.assignmentId,
            assignmentRevision: assignment.assignmentRevision,
            materialisationPlanId: assignment.materialisationPlanId,
            materialisationPlanDigest: assignment.materialisationPlanDigest,
            assignmentDigest: digest,
            transitionedAt: timestamp
        )
        var next = record
        next.highestRevisions[endpoint.instanceID] = assignment.assignmentRevision
        next.assignment = raw
        next.receiptBody = try HomebrewMirrorAssignmentProtocolV1.encodeReceipt(receipt)
        next.receiptDelivered = false
        next.selectedBody = try HomebrewMirrorAssignmentProtocolV1.encodeEffectiveReport(selected)
        next.selectedDelivered = false
        // Retention and selection are durable before either is reported.
        try store.save(next)
        return next
    }

    /// The control plane has no current assignment for this device: clear the
    /// selected one durably, then report it cleared.
    private func clear(
        _ record: HomebrewMirrorAssignmentRecord,
        _ endpoint: HomebrewMirrorEndpointIdentity
    ) throws -> HomebrewMirrorAssignmentRecord {
        guard let raw = record.assignment else { return record }
        var next = record
        next.assignment = nil
        next.receiptBody = nil
        next.selectedBody = nil
        next.receiptDelivered = false
        next.selectedDelivered = false
        if let assignment = try? HomebrewMirrorAssignmentProtocolV1.decodeAssignment(raw),
           assignment.instanceId == endpoint.instanceID
        {
            let cleared = HomebrewMirrorEffectiveReportV1(
                schemaId: HomebrewMirrorAssignmentV1Schema.effectiveReportID,
                protocolVersion: HomebrewMirrorAssignmentLimitsV1.protocolVersion,
                reportId: newEventID(),
                instanceId: endpoint.instanceID,
                deviceId: endpoint.deviceID,
                effectiveState: .cleared,
                assignmentId: assignment.assignmentId,
                assignmentRevision: assignment.assignmentRevision,
                materialisationPlanId: assignment.materialisationPlanId,
                materialisationPlanDigest: assignment.materialisationPlanDigest,
                assignmentDigest: HomebrewMirrorAssignmentProtocolV1.assignmentDigest(raw),
                transitionedAt: Self.timestamp(now())
            )
            next.clearedBody = try HomebrewMirrorAssignmentProtocolV1.encodeEffectiveReport(cleared)
            next.clearedDelivered = false
        }
        try store.save(next)
        return next
    }

    /// Sends the retained receipt, selection and clearing reports that have
    /// not been acknowledged, in that order, and records each success.
    private func deliverPending(_ record: inout HomebrewMirrorAssignmentRecord) async {
        if let body = record.receiptBody, !record.receiptDelivered {
            guard (try? await transport.sendMirrorAssignmentReceipt(body)) != nil else { return }
            record.receiptDelivered = true
            try? store.save(record)
        }
        if let body = record.selectedBody, !record.selectedDelivered, record.receiptDelivered {
            guard (try? await transport.sendMirrorEffectiveReport(body)) != nil else { return }
            record.selectedDelivered = true
            try? store.save(record)
        }
        if let body = record.clearedBody, !record.clearedDelivered {
            guard (try? await transport.sendMirrorEffectiveReport(body)) != nil else { return }
            record.clearedDelivered = true
            try? store.save(record)
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
