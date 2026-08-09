import BrewMDMProtocol
import Foundation

package enum EndpointUpdateStagingCompositionError: Error, Equatable, Sendable {
    case stagedPackageConflict
    case receiptConflict
    case rollbackSourceAbsent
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
        try await journal.drain()
        let resolution = try await client.resolve()
        if let assignment = resolution.assignment {
            try await stageForward(assignment.manifest, journal: journal)
        } else if let rollback = resolution.rollbackAssignment {
            try await stageRollback(rollback, journal: journal)
        }
        return resolution.pollAfterSeconds
    }

    private func stageForward(
        _ manifest: EndpointUpdateManifestV1,
        journal: EndpointUpdateReceiptJournal<ReceiptStore>
    ) async throws {
        if let current = try stager.staged() {
            guard current.manifest == manifest else {
                throw EndpointUpdateStagingCompositionError.stagedPackageConflict
            }
            try await acknowledgeStage(manifest.manifestId, journal: journal)
            return
        }
        guard try await journal.current() == nil else {
            throw EndpointUpdateStagingCompositionError.receiptConflict
        }
        _ = try await downloader.downloadAndStage(
            manifestTransport: try JSONEncoder().encode(manifest),
            stager: stager,
            assessor: assessor
        )
        try await acknowledgeStage(manifest.manifestId, journal: journal)
    }

    private func stageRollback(
        _ rollback: EndpointUpdateRollbackAssignmentV1,
        journal: EndpointUpdateReceiptJournal<ReceiptStore>
    ) async throws {
        guard let current = try stager.staged() else {
            throw EndpointUpdateStagingCompositionError.rollbackSourceAbsent
        }
        guard try await journal.current() == nil else {
            throw EndpointUpdateStagingCompositionError.receiptConflict
        }
        let authorization = try stager.verifyRollbackDirective(
            try JSONEncoder().encode(rollback.directive),
            from: current.manifest
        )
        _ = try await downloader.downloadAndStage(
            manifestTransport: try JSONEncoder().encode(rollback.destinationManifest),
            stager: stager,
            assessor: assessor,
            rollbackAuthorization: authorization
        )
        try await acknowledgeStage(
            rollback.destinationManifest.manifestId,
            journal: journal
        )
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
