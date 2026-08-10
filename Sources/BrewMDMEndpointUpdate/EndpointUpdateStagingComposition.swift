import BrewMDMProtocol
import Foundation

package enum EndpointUpdateStagingCompositionError: Error, Equatable, Sendable {
    case stagedPackageConflict
    case receiptConflict
    case rollbackSourceAbsent
}

/// Which call inside one resolve cycle produced a failure.
///
/// The error types alone cannot say. `EndpointUpdateStagingError.rejected` is
/// thrown by the staged read, by admission, and by revalidation after download,
/// and by the time it reaches the poll loop's single catch the three are
/// indistinguishable. That ambiguity cost a full diagnostic build on 2026-08-10:
/// the reason code correctly said `manifest-rejected` while admission provably
/// accepted the same bytes, and nothing could say which other call it was.
package enum EndpointUpdateStagingStep: String, Equatable, Sendable {
    case receiptDrain = "receipt-drain"
    case resolve
    case stagedRead = "staged-read"
    case receiptRead = "receipt-read"
    case admission
    case download
    case assessment
    case stageWrite = "stage-write"
    case acknowledgement
    case rollbackAuthorization = "rollback-authorization"
}

/// Tags a failure with the step it came from without changing what is thrown.
/// Consumers that only care about the error unwrap `underlying`.
package struct EndpointUpdateStagingStepFailure: Error {
    package let step: EndpointUpdateStagingStep
    package let underlying: any Error
    /// Set only for an admission refusal, where one `rejected` covers several
    /// distinct guards.
    package let refusal: EndpointUpdateAdmissionRefusal?
    /// The digest this endpoint computed over the manifest's canonical signed
    /// bytes, carried only on a signature refusal. Not secret: the identical
    /// value is published in the rollout document, so comparing the two settles
    /// in one log line whether the endpoint framed the bytes that were signed.
    package let manifestDigest: String?

    package init(
        step: EndpointUpdateStagingStep,
        underlying: any Error,
        refusal: EndpointUpdateAdmissionRefusal? = nil,
        manifestDigest: String? = nil
    ) {
        self.step = step
        self.underlying = underlying
        self.refusal = refusal
        self.manifestDigest = manifestDigest
    }
}

/// Carries the assigned manifest identity across a refusal without changing the
/// failure's exact staging step or underlying error. The poll catch needs this
/// UUID for the overwritable refusal report; the log still uses only `digest`.
package struct EndpointUpdateManifestAttributionError: Error {
    package let manifestID: String
    package let underlying: any Error

    package init(manifestID: String, underlying: any Error) {
        self.manifestID = manifestID
        self.underlying = underlying
    }
}

/// Runs `body`, tagging anything it throws with `step`. Cancellation passes
/// through untagged: shutdown is not a failure and must stay distinguishable.
/// An already-tagged failure keeps its original, innermost step.
///
/// Only applied where the thrown error flows straight out to the poll loop. It
/// is deliberately NOT applied around `downloadAndStage`, whose error types are
/// its published contract and are matched on by callers and tests, nor inside
/// `acknowledgeStage`, which catches `EndpointUpdateReceiptJournalError` by type
/// to convert `.conflict`. Wrapping either would change behaviour to improve a
/// log line, which is the wrong trade.
func attributing<Result>(
    _ step: EndpointUpdateStagingStep,
    _ body: () async throws -> Result
) async throws -> Result {
    do {
        return try await body()
    } catch let failure as EndpointUpdateStagingStepFailure {
        throw failure
    } catch is CancellationError {
        throw CancellationError()
    } catch let error as EndpointUpdateAuthenticationError {
        // Must stay untagged. `BrewMDMAuthenticatedDeviceRequest.perform`
        // matches this exact type to decide whether to reacquire a session and
        // retry, and that retry is what carries the poll through an expired
        // credential. Tagging it would silently disable the retry to improve a
        // log line. Auth failures need no tag anyway: the type already places
        // them at the session stage.
        throw error
    } catch {
        throw EndpointUpdateStagingStepFailure(step: step, underlying: error)
    }
}

/// One authenticated resolve cycle. It can download, independently assess,
/// durably stage, and acknowledge a package. It intentionally has no package
/// application or terminal-outcome authority.
package struct EndpointUpdateStagingComposition<
    HTTPTransport: EndpointUpdateHTTPTransport,
    PackageTransport: EndpointUpdatePackageTransport,
    Store: EndpointUpdateStagingStore,
    Verifier: EndpointUpdateSignatureVerifier,
    Assessor: EndpointUpdatePackageAssessing,
    ReceiptStore: EndpointUpdateReceiptStoring
>: Sendable {
    private let client: EndpointUpdateDeliveryClient
    private let downloader: EndpointUpdatePackageDownloader<PackageTransport>
    private let stager: EndpointUpdateStager<Store, Verifier>
    private let assessor: Assessor
    private let receiptStore: ReceiptStore

    package init(
        httpTransport: HTTPTransport,
        packageTransport: PackageTransport,
        stager: EndpointUpdateStager<Store, Verifier>,
        assessor: Assessor,
        receiptStore: ReceiptStore
    ) {
        client = EndpointUpdateDeliveryClient(transport: httpTransport)
        downloader = EndpointUpdatePackageDownloader(transport: packageTransport)
        self.stager = stager
        self.assessor = assessor
        self.receiptStore = receiptStore
    }

    @discardableResult
    package func runOnce() async throws -> UInt64 {
        let journal = EndpointUpdateReceiptJournal(
            store: receiptStore,
            client: client,
            terminalCleanup: { try stager.clear() }
        )
        try await attributing(.receiptDrain) { try await journal.drain() }
        let resolution = try await attributing(.resolve) { try await client.resolve() }
        if let assignment = resolution.assignment {
            try await attributingManifest(assignment.manifest.manifestId) {
                try await stageForward(assignment.manifest, journal: journal)
            }
        } else if let rollback = resolution.rollbackAssignment {
            try await attributingManifest(rollback.destinationManifest.manifestId) {
                try await stageRollback(rollback, journal: journal)
            }
        }
        return resolution.pollAfterSeconds
    }

    private func attributingManifest<Result>(
        _ manifestID: String,
        _ body: () async throws -> Result
    ) async throws -> Result {
        do {
            return try await body()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as EndpointUpdateAuthenticationError {
            throw error
        } catch {
            throw EndpointUpdateManifestAttributionError(manifestID: manifestID, underlying: error)
        }
    }

    private func stageForward(
        _ manifest: EndpointUpdateManifestV1,
        journal: EndpointUpdateReceiptJournal<ReceiptStore>
    ) async throws {
        if let current = try await attributing(.stagedRead, { try stager.staged() }) {
            guard current.manifest == manifest else {
                throw EndpointUpdateStagingCompositionError.stagedPackageConflict
            }
            try await acknowledgeStage(manifest.manifestId, journal: journal)
            return
        }
        guard try await attributing(.receiptRead, { try await journal.current() }) == nil else {
            throw EndpointUpdateStagingCompositionError.receiptConflict
        }
        let admission = try admit(manifest)
        _ = try await downloader.downloadAndStage(
            admission,
            stager: stager,
            assessor: assessor
        )
        try await acknowledgeStage(manifest.manifestId, journal: journal)
    }

    private func stageRollback(
        _ rollback: EndpointUpdateRollbackAssignmentV1,
        journal: EndpointUpdateReceiptJournal<ReceiptStore>
    ) async throws {
        guard let current = try await attributing(.stagedRead, { try stager.staged() }) else {
            throw EndpointUpdateStagingCompositionError.rollbackSourceAbsent
        }
        guard try await attributing(.receiptRead, { try await journal.current() }) == nil else {
            throw EndpointUpdateStagingCompositionError.receiptConflict
        }
        let authorization = try await attributing(.rollbackAuthorization) {
            try stager.verifyRollbackDirective(rollback.directive, from: current.manifest)
        }
        let admission = try admit(
            rollback.destinationManifest,
            rollbackAuthorization: authorization
        )
        _ = try await downloader.downloadAndStage(
            admission,
            stager: stager,
            assessor: assessor,
            rollbackAuthorization: authorization
        )
        try await acknowledgeStage(
            rollback.destinationManifest.manifestId,
            journal: journal
        )
    }

    /// Admission, attributed. On refusal it asks the stager to classify why,
    /// which is a pure read that throws nothing, so the thrown error is
    /// unchanged and only the diagnostic is richer.
    private func admit(
        _ manifest: EndpointUpdateManifestV1,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) throws -> EndpointUpdateAdmission {
        do {
            return try stager.admit(manifest, rollbackAuthorization: rollbackAuthorization)
        } catch {
            let refusal = stager.admissionRefusal(
                manifest,
                rollbackAuthorization: rollbackAuthorization
            )
            throw EndpointUpdateStagingStepFailure(
                step: .admission,
                underlying: error,
                refusal: refusal,
                manifestDigest: refusal == .signatureMismatch
                    ? try? EndpointUpdateProtocolV1.manifestDigest(manifest)
                    : nil
            )
        }
    }

    private func acknowledgeStage(
        _ manifestID: String,
        journal: EndpointUpdateReceiptJournal<ReceiptStore>
    ) async throws {
        do {
            try await journal.enqueueStage(manifestID: manifestID)
            try await journal.drain()
        } catch let error as EndpointUpdateReceiptJournalError {
            if error == .conflict {
                throw EndpointUpdateStagingCompositionError.receiptConflict
            }
            throw error
        }
    }
}
