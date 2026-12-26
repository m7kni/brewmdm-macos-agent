import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Synchronization

/// Identifies the daemon's current verified enrolment binding so scope fetches
/// and receipt uploads never cross a re-enrolment or authority boundary.
public struct AppReportingEnrolmentGeneration: Equatable, Sendable {
    public let origin: String
    public let instanceID: String
    public let deviceID: String
    public let keyID: String
    public let deviceAuthorityVersion: UInt64
    public let expectedPolicyKeyEpoch: UInt64?

    public init(
        origin: String,
        instanceID: String,
        deviceID: String,
        keyID: String,
        deviceAuthorityVersion: UInt64,
        expectedPolicyKeyEpoch: UInt64?
    ) {
        self.origin = origin
        self.instanceID = instanceID
        self.deviceID = deviceID
        self.keyID = keyID
        self.deviceAuthorityVersion = deviceAuthorityVersion
        self.expectedPolicyKeyEpoch = expectedPolicyKeyEpoch
    }
}

public enum AppObservationReportDisposition: Equatable, Sendable {
    case completed
    case notEnrolled
    case generationChanged
    case routeUnavailable
    case unavailable
}

public struct AppObservationReportPassSummary: Equatable, Sendable {
    public let disposition: AppObservationReportDisposition
    public let scopesFetched: Int
    public let receiptsSubmitted: Int
    public let scopesWithdrawn: Int
    public let scopesSkippedClockSkew: Int
    public let receiptsRejected: Int

    public init(
        disposition: AppObservationReportDisposition,
        scopesFetched: Int = 0,
        receiptsSubmitted: Int = 0,
        scopesWithdrawn: Int = 0,
        scopesSkippedClockSkew: Int = 0,
        receiptsRejected: Int = 0
    ) {
        self.disposition = disposition
        self.scopesFetched = scopesFetched
        self.receiptsSubmitted = receiptsSubmitted
        self.scopesWithdrawn = scopesWithdrawn
        self.scopesSkippedClockSkew = scopesSkippedClockSkew
        self.receiptsRejected = receiptsRejected
    }
}

public struct DefinitionFileReportSummary: Equatable, Sendable {
    public var disposition: AppObservationReportDisposition
    public var scopesFetched = 0
    public var receiptsSubmitted = 0
    public var scopesRefused = 0
    public var scopesSkippedClockSkew = 0
    public var readingsFailed = 0
    public var scopesWithdrawn = 0
    public var receiptsRejected = 0

    public init(disposition: AppObservationReportDisposition) {
        self.disposition = disposition
    }

    func ending(_ disposition: AppObservationReportDisposition) -> Self {
        var summary = self
        summary.disposition = disposition
        return summary
    }
}

/// Fetches current-enrolment app reporting scopes, observes local read-only state,
/// and submits bounded receipts for the exact current generation. Stops and
/// clears retained scope state cleanly on withdrawal or re-enrolment.
public actor AppObservationReportClient {
    private static let maximumConcurrentUploads = 8

    private let currentGeneration: @Sendable () async throws -> AppReportingEnrolmentGeneration?
    private let sessionAcquirer: any DeviceSessionAcquiring
    private let transport: any AgentHTTPTransport
    private let pendingAppObserver: any PendingAppRunningStateObserving
    private let patcherProgressObserver: any AppAutoPatchProgressObserving
    private let signatureReader: any InstalledAppSignatureReading
    private let definitionFileReader: any DefinitionFileReading
    private let now: @Sendable () -> UInt64
    private let maximumPages: Int
    private let maximumScopesPerPage: Int

    private var boundGeneration: AppReportingEnrolmentGeneration?
    private var retainedScopeIDs: Set<String> = []

    public init(
        currentGeneration: @escaping @Sendable () async throws -> AppReportingEnrolmentGeneration?,
        sessionAcquirer: any DeviceSessionAcquiring,
        transport: any AgentHTTPTransport,
        pendingAppObserver: any PendingAppRunningStateObserving = DarwinPendingAppRunningStateObserver(),
        patcherProgressObserver: any AppAutoPatchProgressObserving = AppAutoPatchProgressCollector(),
        signatureReader: any InstalledAppSignatureReading = DarwinInstalledAppSignatureReader(),
        definitionFileReader: any DefinitionFileReading = DarwinDefinitionFileReader(),
        now: @escaping @Sendable () -> UInt64 = {
            let seconds = Date().timeIntervalSince1970
            return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
        },
        maximumPages: Int = AppObservationReportLimits.defaultMaximumScopePages,
        maximumScopesPerPage: Int = AppObservationReportLimits.defaultMaximumScopesPerPage
    ) {
        precondition(maximumPages > 0)
        precondition(maximumScopesPerPage > 0)
        self.currentGeneration = currentGeneration
        self.sessionAcquirer = sessionAcquirer
        self.transport = transport
        self.pendingAppObserver = pendingAppObserver
        self.patcherProgressObserver = patcherProgressObserver
        self.signatureReader = signatureReader
        self.definitionFileReader = definitionFileReader
        self.now = now
        self.maximumPages = maximumPages
        self.maximumScopesPerPage = maximumScopesPerPage
    }

    public func retainedGeneration() -> AppReportingEnrolmentGeneration? {
        boundGeneration
    }

    public func retainedScopeIdentifiers() -> Set<String> {
        retainedScopeIDs
    }

    public func reset() {
        boundGeneration = nil
        retainedScopeIDs.removeAll()
    }

    public func reportOnce() async throws -> AppObservationReportPassSummary {
        try Task.checkCancellation()
        guard let generation = try await currentGeneration() else {
            reset()
            return AppObservationReportPassSummary(disposition: .notEnrolled)
        }
        if boundGeneration != generation {
            retainedScopeIDs.removeAll()
            boundGeneration = generation
        }

        let scopeOutcome = try await fetchAllScopes(expectedGeneration: generation)
        let scopes: [AppReportingScopeV1]
        switch scopeOutcome {
        case .scopes(let fetched):
            scopes = fetched
        case .generationChanged:
            reset()
            return AppObservationReportPassSummary(disposition: .generationChanged)
        case .routeUnavailable:
            retainedScopeIDs.removeAll()
            return AppObservationReportPassSummary(disposition: .routeUnavailable)
        case .unavailable:
            return AppObservationReportPassSummary(disposition: .unavailable)
        }

        guard try await currentGeneration() == generation else {
            reset()
            return AppObservationReportPassSummary(disposition: .generationChanged)
        }
        if scopes.isEmpty {
            retainedScopeIDs.removeAll()
            return AppObservationReportPassSummary(disposition: .completed)
        }

        retainedScopeIDs = Set(scopes.map(\.scopeId))
        return try await submitReceipts(for: scopes, generation: generation)
    }

    private enum ScopeFetchOutcome {
        case scopes([AppReportingScopeV1])
        case generationChanged
        case routeUnavailable
        case unavailable
    }

    private func fetchAllScopes(
        expectedGeneration: AppReportingEnrolmentGeneration
    ) async throws -> ScopeFetchOutcome {
        var cursor: String?
        var allScopes: [AppReportingScopeV1] = []
        var seenScopeIDs: Set<String> = []
        let transport = self.transport

        for pageIndex in 0 ..< maximumPages {
            try Task.checkCancellation()
            let after = cursor
            let responseOutcome = try await performAuthenticated(
                expectedGeneration: expectedGeneration
            ) { credential in
                try await transport.appReportingScope(after: after, credential: credential)
            }
            guard case .response(let response) = responseOutcome else {
                return .generationChanged
            }
            switch response.statusCode {
            case 200:
                guard response.contentEncoding == nil,
                      response.cacheControl == "no-store",
                      response.contentType == "application/json"
                else {
                    throw AppObservationReportError.invalidScopeResponse
                }
                let page = try AppReportingScopeDecoder.decodePage(
                    response.body,
                    maximumScopesPerPage: maximumScopesPerPage
                )
                for scope in page.scopes {
                    guard seenScopeIDs.insert(scope.scopeId).inserted else {
                        throw AppObservationReportError.invalidScopeResponse
                    }
                    allScopes.append(scope)
                }
                guard let nextAfter = page.nextAfter else {
                    return .scopes(allScopes)
                }
                if let previous = cursor, nextAfter <= previous {
                    throw AppObservationReportError.invalidScopeResponse
                }
                guard pageIndex + 1 < maximumPages else {
                    throw AppObservationReportError.invalidScopeResponse
                }
                cursor = nextAfter
            case 404:
                return .routeUnavailable
            case _ where response.isTemporarilyUnavailable:
                return .unavailable
            default:
                throw AppObservationReportError.invalidScopeResponse
            }
        }
        throw AppObservationReportError.invalidScopeResponse
    }

    private func submitReceipts(
        for scopes: [AppReportingScopeV1],
        generation: AppReportingEnrolmentGeneration
    ) async throws -> AppObservationReportPassSummary {
        let transport = self.transport
        let now = self.now
        let pass = ObservationPass(
            pending: pendingAppObserver, patcher: patcherProgressObserver, signatures: signatureReader
        )
        let (batch, preparation) = try await performUploadBatch(
            for: scopes, expectedGeneration: generation, preparation: (pass: pass, skippedClockSkew: 0)
        ) { scope, preparation in
            let pass = preparation.pass
            let sampledAt = pass.sampleTime(for: scope.kind) ?? now()
            guard sampledAt <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds),
                  sampledAt >= scope.issuedAt
            else {
                preparation.skippedClockSkew += 1
                return nil
            }

            // Reading the host can wait on a child process.
            let (receipt, sampled) = try await BlockingWaitExecutor.run {
                var pass = pass
                pass.recordSample(of: scope.kind, at: sampledAt, scopes: scopes)
                return (try Self.buildReceiptBody(for: scope, sampledAt: sampledAt, pass: pass), pass)
            }
            preparation.pass = sampled
            return Self.preparedUpload(for: scope, receipt: receipt, transport: transport)
        }

        for scopeID in batch.withdrawnScopeIDs {
            retainedScopeIDs.remove(scopeID)
        }
        let disposition = batch.earlyStop ?? .completed
        if disposition == .generationChanged {
            reset()
        } else if disposition == .routeUnavailable {
            retainedScopeIDs.removeAll()
        }
        return AppObservationReportPassSummary(
            disposition: disposition,
            scopesFetched: scopes.count,
            receiptsSubmitted: batch.submitted,
            scopesWithdrawn: batch.withdrawn,
            scopesSkippedClockSkew: preparation.skippedClockSkew,
            receiptsRejected: batch.rejected
        )
    }

    private struct PreparedReceiptUpload: Sendable {
        let scopeID: String
        let primarySend: @Sendable (DeviceSessionCredential) async throws -> AgentHTTPResponse
        let olderSend: (@Sendable (DeviceSessionCredential) async throws -> AgentHTTPResponse)?
    }

    private enum SingleUploadOutcome: Sendable {
        case generationChanged
        case accepted
        case withdrawn(String)
        case routeUnavailable
        case unavailable
        case rejected

        var stopDisposition: AppObservationReportDisposition? {
            switch self {
            case .generationChanged: return .generationChanged
            case .routeUnavailable: return .routeUnavailable
            case .unavailable: return .unavailable
            case .accepted, .withdrawn, .rejected: return nil
            }
        }
    }

    private struct UploadBatchOutcome: Sendable {
        var earlyStop: AppObservationReportDisposition?
        var submitted = 0
        var withdrawn = 0
        var rejected = 0
        var withdrawnScopeIDs: [String] = []

        mutating func apply(_ outcome: SingleUploadOutcome) {
            switch outcome {
            case .accepted:
                submitted += 1
            case .withdrawn(let scopeID):
                withdrawn += 1
                withdrawnScopeIDs.append(scopeID)
            case .rejected:
                rejected += 1
            case .generationChanged, .routeUnavailable, .unavailable:
                if earlyStop == nil || outcome.stopDisposition == .generationChanged {
                    earlyStop = outcome.stopDisposition
                }
            }
        }
    }

    private static func preparedUpload(
        for scope: AppReportingScopeV1,
        receipt: ReceiptBody,
        transport: any AgentHTTPTransport
    ) -> PreparedReceiptUpload {
        let scopeKind = scope.kind
        let makeSend: (Data) -> @Sendable (DeviceSessionCredential) async throws -> AgentHTTPResponse = { body in
            { credential in
                switch scopeKind {
                case .pendingApp:
                    return try await transport.pendingAppObservationReceipt(body: body, credential: credential)
                case .patcherProgress:
                    return try await transport.patcherProgressObservationReceipt(body: body, credential: credential)
                }
            }
        }
        return PreparedReceiptUpload(
            scopeID: scope.scopeId,
            primarySend: makeSend(receipt.body),
            olderSend: receipt.olderBody.map(makeSend)
        )
    }

    private enum UploadBatchEvent<Preparation: Sendable>: Sendable {
        case prepared(PreparedReceiptUpload?, Preparation)
        case uploaded(SingleUploadOutcome?)
    }

    private func performUploadBatch<Scope: Sendable, Preparation: Sendable>(
        for scopes: [Scope],
        expectedGeneration: AppReportingEnrolmentGeneration,
        preparation initialPreparation: Preparation,
        prepare: @escaping @Sendable (Scope, inout Preparation) async throws -> PreparedReceiptUpload?
    ) async throws -> (UploadBatchOutcome, Preparation) {
        let currentGeneration = self.currentGeneration
        let sessionAcquirer = self.sessionAcquirer
        // A child closes admission before returning a terminal result, even if the parent
        // still has an earlier completion to handle before it can cancel the group.
        let stopping = Mutex(false)
        return try await withThrowingTaskGroup(of: UploadBatchEvent<Preparation>.self) { group in
            var batch = UploadBatchOutcome()
            var preparation = initialPreparation
            var remaining = scopes.makeIterator()
            var preparing = false
            var inFlight = 0
            while true {
                try Task.checkCancellation()
                // Keep one preparation in flight so samples stay sequential, but handle
                // upload completions even while that preparation is waiting on the host.
                if !preparing, inFlight < Self.maximumConcurrentUploads,
                   !stopping.withLock({ $0 }), let scope = remaining.next() {
                    preparing = true
                    group.addTask { [preparation] in
                        guard !stopping.withLock({ $0 }) else { return .prepared(nil, preparation) }
                        try Task.checkCancellation()
                        var updated = preparation
                        let upload = try await prepare(scope, &updated)
                        return .prepared(upload, updated)
                    }
                }
                do {
                    guard let event = try await group.next() else { return (batch, preparation) }
                    switch event {
                    case .prepared(let upload, let updated):
                        preparing = false
                        preparation = updated
                        guard let upload, !stopping.withLock({ $0 }) else { continue }
                        inFlight += 1
                        group.addTask {
                            guard !stopping.withLock({ $0 }) else { return .uploaded(nil) }
                            do {
                                let outcome = try await Self.uploadSingleReceipt(
                                    upload,
                                    expectedGeneration: expectedGeneration,
                                    currentGeneration: currentGeneration,
                                    sessionAcquirer: sessionAcquirer
                                )
                                if outcome.stopDisposition != nil {
                                    stopping.withLock { $0 = true }
                                }
                                return .uploaded(outcome)
                            } catch {
                                stopping.withLock { $0 = true }
                                throw error
                            }
                        }
                    case .uploaded(let outcome):
                        inFlight -= 1
                        if let outcome {
                            batch.apply(outcome)
                            if outcome.stopDisposition != nil { group.cancelAll() }
                        }
                    }
                } catch where !Task.isCancelled && batch.earlyStop != nil {
                    // Drain cancelled children without replacing the terminal disposition.
                    if error is CancellationError { continue }
                    switch error as? AppObservationReportError {
                    case .cancelled, .unavailable: continue
                    default: throw error
                    }
                }
            }
        }
    }

    private static func uploadSingleReceipt(
        _ upload: PreparedReceiptUpload,
        expectedGeneration: AppReportingEnrolmentGeneration,
        currentGeneration: @Sendable () async throws -> AppReportingEnrolmentGeneration?,
        sessionAcquirer: any DeviceSessionAcquiring
    ) async throws -> SingleUploadOutcome {
        var responseOutcome = try await performAuthenticated(
            expectedGeneration: expectedGeneration,
            currentGeneration: currentGeneration,
            sessionAcquirer: sessionAcquirer,
            send: upload.primarySend
        )
        // A server that does not know the newer form answers 400. It takes the same sample in the older one.
        if case .response(let response) = responseOutcome,
           response.statusCode == 400,
           let olderSend = upload.olderSend {
            responseOutcome = try await performAuthenticated(
                expectedGeneration: expectedGeneration,
                currentGeneration: currentGeneration,
                sessionAcquirer: sessionAcquirer,
                send: olderSend
            )
        }
        guard case .response(let response) = responseOutcome else {
            return .generationChanged
        }
        switch response.statusCode {
        case 204 where response.body.isEmpty
            && response.contentEncoding == nil
            && response.cacheControl == "no-store":
            return .accepted
        case 409:
            return .withdrawn(upload.scopeID)
        case 404:
            return .routeUnavailable
        case _ where response.isTemporarilyUnavailable:
            return .unavailable
        default:
            return .rejected
        }
    }

    /// The host reads shared by one pass. A receipt is dated when its evidence
    /// was read, so scopes that share a read share its time.
    private struct ObservationPass: Sendable {
        let pending: any PendingAppRunningStateObserving
        let patcher: any AppAutoPatchProgressObserving
        let signatureReader: any InstalledAppSignatureReading
        private var pendingSampledAt: UInt64?
        private var patcherSampledAt: [String: UInt64] = [:]
        /// By expected release, then by bundle identifier.
        private var signatures: [String: [String: InstalledSignatureV2]] = [:]

        init(
            pending: any PendingAppRunningStateObserving,
            patcher: any AppAutoPatchProgressObserving,
            signatures: any InstalledAppSignatureReading
        ) {
            self.pending = pending.observationPass()
            self.patcher = patcher.observationPass()
            signatureReader = signatures
        }

        func signature(of bundleIdentifier: String, expectedRelease: String) -> InstalledSignatureV2 {
            signatures[expectedRelease]?[bundleIdentifier] ?? InstalledSignatureV2(result: .unreadable)
        }

        func sampleTime(for kind: AppReportingScopeKindV1) -> UInt64? {
            switch kind {
            case .pendingApp: return pendingSampledAt
            case .patcherProgress(let expectedRelease, _): return patcherSampledAt[expectedRelease]
            }
        }

        /// Reads the signatures of every scope that shares this sample, so that its time is theirs too.
        mutating func recordSample(
            of kind: AppReportingScopeKindV1, at sampledAt: UInt64, scopes: [AppReportingScopeV1]
        ) {
            switch kind {
            case .pendingApp: pendingSampledAt = sampledAt
            case .patcherProgress(let expectedRelease, _):
                patcherSampledAt[expectedRelease] = sampledAt
                guard signatures[expectedRelease] == nil else { return }
                let sharing = scopes.filter {
                    guard case .patcherProgress(expectedRelease, _) = $0.kind else { return false }
                    return true
                }
                signatures[expectedRelease] = signatureReader.installedSignatures(
                    bundleIdentifiers: Set(sharing.map(\.bundleIdentifier))
                )
            }
        }
    }

    private struct ReceiptBody: Sendable {
        let body: Data
        /// The same sample for a server that does not know the form of `body`.
        var olderBody: Data?
    }

    private static func buildReceiptBody(
        for scope: AppReportingScopeV1,
        sampledAt: UInt64,
        pass: ObservationPass
    ) throws -> ReceiptBody {
        switch scope.kind {
        case .pendingApp:
            let rawEvidence = pass.pending.observeRunningState(
                bundleIdentifier: scope.bundleIdentifier,
                sampledAt: sampledAt
            )
            let evidence = Self.normalizePendingEvidence(
                rawEvidence,
                issuedAt: scope.issuedAt,
                sampledAt: sampledAt
            )
            let receipt = PendingAppReceiptV1(
                schemaId: pendingAppReceiptSchemaIdV1,
                protocolVersion: AppObservationReceiptsLimitsV1.formatVersion,
                scopeId: scope.scopeId,
                bundleIdentifier: scope.bundleIdentifier,
                sampledAt: sampledAt,
                evidence: evidence
            )
            return ReceiptBody(body: try AppObservationReceiptEncoder.encodePendingApp(receipt))
        case .patcherProgress(let expectedRelease, let patcherLabel):
            let target = PatcherProgressScopeTarget(
                bundleIdentifier: scope.bundleIdentifier,
                expectedPatcherRelease: expectedRelease,
                patcherLabel: patcherLabel,
                targetVersion: scope.targetVersion,
                issuedAt: scope.issuedAt
            )
            let rawEvidence = pass.patcher.observeProgress(
                target: target,
                sampledAt: sampledAt
            )
            let evidence = Self.normalizePatcherEvidence(
                rawEvidence,
                issuedAt: scope.issuedAt,
                sampledAt: sampledAt
            )
            let receipt = PatcherProgressReceiptV2(
                schemaId: patcherProgressReceiptSchemaIdV2,
                protocolVersion: patcherProgressReceiptV2ProtocolVersion,
                scopeId: scope.scopeId,
                bundleIdentifier: scope.bundleIdentifier,
                expectedPatcherRelease: expectedRelease,
                sampledAt: sampledAt,
                evidence: evidence,
                installedSignature: pass.signature(of: scope.bundleIdentifier, expectedRelease: expectedRelease)
            )
            let older = PatcherProgressReceiptV1(
                schemaId: patcherProgressReceiptSchemaIdV1,
                protocolVersion: AppObservationReceiptsLimitsV1.formatVersion,
                scopeId: scope.scopeId,
                bundleIdentifier: scope.bundleIdentifier,
                expectedPatcherRelease: expectedRelease,
                sampledAt: sampledAt,
                evidence: evidence
            )
            return ReceiptBody(
                body: try AppObservationReceiptEncoder.encodePatcherProgress(receipt),
                olderBody: try AppObservationReceiptEncoder.encodePatcherProgress(older)
            )
        }
    }

    private static func normalizePendingEvidence(
        _ raw: PendingAppEvidenceV1,
        issuedAt: UInt64,
        sampledAt: UInt64
    ) -> PendingAppEvidenceV1 {
        switch raw.result {
        case .observed:
            guard let observedAt = raw.observedAt,
                  observedAt == sampledAt,
                  let state = raw.runningState
            else {
                return PendingAppEvidenceV1(result: .unknown)
            }
            return PendingAppEvidenceV1(
                result: .observed,
                observedAt: observedAt,
                runningState: state
            )
        case .stale:
            guard let observedAt = raw.observedAt,
                  observedAt >= issuedAt,
                  observedAt <= sampledAt,
                  raw.runningState == nil
            else {
                return PendingAppEvidenceV1(result: .unknown)
            }
            return PendingAppEvidenceV1(result: .stale, observedAt: observedAt, runningState: nil)
        case .unknown:
            return PendingAppEvidenceV1(result: .unknown)
        }
    }

    private static func normalizePatcherEvidence(
        _ raw: PatcherProgressEvidenceV1,
        issuedAt: UInt64,
        sampledAt: UInt64
    ) -> PatcherProgressEvidenceV1 {
        switch raw.result {
        case .observed:
            guard let observedAt = raw.observedAt,
                  observedAt >= issuedAt,
                  observedAt <= sampledAt,
                  let stage = raw.stage
            else {
                return PatcherProgressEvidenceV1(result: .unknown)
            }
            return PatcherProgressEvidenceV1(
                result: .observed,
                observedAt: observedAt,
                stage: stage
            )
        case .stale:
            guard let observedAt = raw.observedAt,
                  observedAt >= issuedAt,
                  observedAt <= sampledAt,
                  raw.stage == nil
            else {
                return PatcherProgressEvidenceV1(result: .unknown)
            }
            return PatcherProgressEvidenceV1(
                result: .stale,
                observedAt: observedAt,
                stage: nil
            )
        case .unknown:
            return PatcherProgressEvidenceV1(result: .unknown)
        }
    }

    private enum AuthenticatedResponseOutcome {
        case response(AgentHTTPResponse)
        case generationChanged
    }

    private func performAuthenticated(
        expectedGeneration: AppReportingEnrolmentGeneration,
        send: @Sendable (DeviceSessionCredential) async throws -> AgentHTTPResponse
    ) async throws -> AuthenticatedResponseOutcome {
        try await Self.performAuthenticated(
            expectedGeneration: expectedGeneration,
            currentGeneration: currentGeneration,
            sessionAcquirer: sessionAcquirer,
            send: send
        )
    }

    private static func performAuthenticated(
        expectedGeneration: AppReportingEnrolmentGeneration,
        currentGeneration: @Sendable () async throws -> AppReportingEnrolmentGeneration?,
        sessionAcquirer: any DeviceSessionAcquiring,
        send: @Sendable (DeviceSessionCredential) async throws -> AgentHTTPResponse
    ) async throws -> AuthenticatedResponseOutcome {
        for attempt in 0 ..< 2 {
            try Task.checkCancellation()
            guard try await currentGeneration() == expectedGeneration else {
                return .generationChanged
            }
            let credential: DeviceSessionCredential
            do {
                credential = try await sessionAcquirer.acquireSession()
            } catch is CancellationError {
                throw AppObservationReportError.cancelled
            } catch let error as DeviceSessionAcquisitionError where error == .cancelled {
                throw AppObservationReportError.cancelled
            } catch {
                throw AppObservationReportError.unavailable
            }
            guard try await currentGeneration() == expectedGeneration else {
                return .generationChanged
            }
            // A sibling may have stopped the batch while this request waited for authentication.
            try Task.checkCancellation()
            let response: AgentHTTPResponse
            do {
                response = try await send(credential)
            } catch is CancellationError {
                throw AppObservationReportError.cancelled
            } catch let error as AgentHTTPTransportError where error == .cancelled {
                throw AppObservationReportError.cancelled
            } catch {
                throw AppObservationReportError.unavailable
            }
            if response.statusCode == 401 {
                await sessionAcquirer.invalidateSession(rejectedCredential: credential)
                if attempt == 0 {
                    continue
                }
                throw AppObservationReportError.unauthorized
            }
            return .response(response)
        }
        throw AppObservationReportError.unauthorized
    }
}

extension AppObservationReportClient {
    /// Reads the reviewed definition files each current scope names and reports size and digest.
    /// An unreadable file or a scope outside the fixed list sends nothing for that scope.
    public func reportDefinitionFilesOnce() async throws -> DefinitionFileReportSummary {
        try Task.checkCancellation()
        guard let generation = try await currentGeneration() else {
            return DefinitionFileReportSummary(disposition: .notEnrolled)
        }
        var summary = DefinitionFileReportSummary(disposition: .completed)
        let scopes: [DefinitionFileScopeV1]
        switch try await fetchDefinitionScopes(generation: generation) {
        case .scopes(let fetched): scopes = fetched
        case .ended(let disposition): return summary.ending(disposition)
        }
        summary.scopesFetched = scopes.count

        let transport = self.transport
        let (batch, preparedSummary) = try await performUploadBatch(
            for: scopes, expectedGeneration: generation, preparation: summary
        ) { scope, summary in
            guard let body = try await self.definitionFileReceiptBody(for: scope, summary: &summary) else {
                return nil
            }
            return PreparedReceiptUpload(
                scopeID: scope.scopeId,
                primarySend: { credential in
                    try await transport.definitionFileReceipt(body: body, credential: credential)
                },
                olderSend: nil
            )
        }

        summary = preparedSummary
        summary.receiptsSubmitted = batch.submitted
        summary.scopesWithdrawn = batch.withdrawn
        summary.receiptsRejected = batch.rejected
        if let earlyStop = batch.earlyStop {
            return summary.ending(earlyStop)
        }
        return summary
    }

    private enum DefinitionScopeOutcome {
        case scopes([DefinitionFileScopeV1])
        case ended(AppObservationReportDisposition)
    }

    private func fetchDefinitionScopes(
        generation: AppReportingEnrolmentGeneration
    ) async throws -> DefinitionScopeOutcome {
        var scopes: [DefinitionFileScopeV1] = []
        var cursor: String?
        let transport = self.transport
        for _ in 0 ..< maximumPages {
            try Task.checkCancellation()
            let after = cursor
            let outcome = try await performAuthenticated(expectedGeneration: generation) { credential in
                try await transport.definitionFileScope(after: after, credential: credential)
            }
            guard case .response(let response) = outcome else { return .ended(.generationChanged) }
            // A server without the route is older than this reading.
            if response.statusCode == 404 { return .ended(.routeUnavailable) }
            // 409 says the pairing or target moved while the server read it, so ask again later.
            if response.isTemporarilyUnavailable || response.statusCode == 409 { return .ended(.unavailable) }
            guard response.statusCode == 200,
                  response.contentEncoding == nil,
                  response.cacheControl == "no-store",
                  response.contentType == "application/json",
                  let page = try? DefinitionFilesProtocolV1.decodeScopePage(response.body)
            else {
                throw AppObservationReportError.invalidScopeResponse
            }
            scopes += page.scopes
            guard let nextAfter = page.nextAfter else { return .scopes(scopes) }
            guard cursor.map({ nextAfter > $0 }) ?? true else { break }
            cursor = nextAfter
        }
        throw AppObservationReportError.invalidScopeResponse
    }

    /// Returns nil, and counts why, when nothing may be sent for this scope.
    private nonisolated func definitionFileReceiptBody(
        for scope: DefinitionFileScopeV1,
        summary: inout DefinitionFileReportSummary
    ) async throws -> Data? {
        guard scope.root.utf8.elementsEqual(DefinitionFileLocations.root.utf8),
              scope.paths.allSatisfy({ DefinitionFileLocations.paths.contains($0) })
        else {
            summary.scopesRefused += 1
            return nil
        }
        // Wire times are whole seconds, so a reading in the second of issue could precede the send.
        let observedAt = now()
        guard observedAt > scope.issuedAt,
              observedAt <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds)
        else {
            summary.scopesSkippedClockSkew += 1
            return nil
        }
        let reader = definitionFileReader
        let paths = scope.paths
        let files = try await BlockingWaitExecutor.run {
            reader.read(paths: paths, maximumBytes: DefinitionFilesLimitsV1.fileSizeBytes)
        }
        guard let files else {
            summary.readingsFailed += 1
            return nil
        }
        let receipt = DefinitionFileReceiptV1(
            schemaId: definitionFileReceiptSchemaIdV1,
            protocolVersion: DefinitionFilesLimitsV1.formatVersion,
            scopeId: scope.scopeId,
            attemptId: scope.attemptId,
            observedAt: observedAt,
            files: files.map { DefinitionFileV1(path: $0.path, size: $0.size, sha256: $0.sha256) }
        )
        let root: [String: Any] = [
            "schemaId": receipt.schemaId,
            "protocolVersion": receipt.protocolVersion,
            "scopeId": receipt.scopeId,
            "attemptId": receipt.attemptId,
            "observedAt": receipt.observedAt,
            "files": receipt.files.map { ["path": $0.path, "size": $0.size, "sha256": $0.sha256] as [String: Any] },
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes]
        ), (try? DefinitionFilesProtocolV1.decodeReceipt(data)) == receipt
        else {
            throw AppObservationReportError.invalidReceipt
        }
        return data
    }
}
