import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMDiagnostics
import BrewMDMEndpointUpdate
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMProtocol
import BrewMDMReportingTransport
import Foundation

#if BREWMDM_BUILD_VARIANT_TEST
private typealias BrewMDMDaemonEndpointUpdateSignatureVerifier =
    EndpointUpdateTestRootSignatureVerifier
#else
private typealias BrewMDMDaemonEndpointUpdateSignatureVerifier =
    EndpointUpdateProductionRootSignatureVerifier
#endif

package struct BrewMDMDaemonEndpointUpdateComposition: Sendable {
    private let custodian: BrewMDMEnrollmentCustodian
    private let target: EndpointUpdateTarget
    private let installedReleaseVersion: String
    private let stagingStore: DarwinEndpointUpdateStore
    private let receiptStore: DarwinEndpointUpdateReceiptStore
    private let failureStore: DarwinEndpointUpdateApplyFailureStore
    private let assessor: EndpointUpdatePackageAssessor<
        DarwinEndpointUpdateGatekeeperAssessor,
        EndpointUpdateXARMetadataReader
    >
    private let logger: any BrewMDMEndpointLogging
    private let now: @Sendable () -> UInt64
    private let diagnosticsStore: DarwinDiagnosticsLevelStore

    package init(
        agentVersion: String,
        installedReleaseVersion: String,
        developerTeamIdentifier: String,
        custodian: BrewMDMEnrollmentCustodian,
        logger: any BrewMDMEndpointLogging,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.logger = logger
        let operatingSystem = ProcessInfo.processInfo.operatingSystemVersion
        target = EndpointUpdateTarget(
            packageIdentifier: BrewMDMAgentBuild.variant.installerPackageIdentifier,
            developerTeamIdentifier: developerTeamIdentifier,
            agentVersion: agentVersion,
            macOSVersion: "\(operatingSystem.majorVersion).\(operatingSystem.minorVersion).\(operatingSystem.patchVersion)"
        )
        self.installedReleaseVersion = installedReleaseVersion
        self.custodian = custodian
        stagingStore = DarwinEndpointUpdateStore()
        receiptStore = DarwinEndpointUpdateReceiptStore()
        failureStore = DarwinEndpointUpdateApplyFailureStore()
        assessor = EndpointUpdatePackageAssessor(
            gatekeeper: DarwinEndpointUpdateGatekeeperAssessor(),
            metadataReader: EndpointUpdateXARMetadataReader()
        )
        self.now = now
        diagnosticsStore = DarwinDiagnosticsLevelStore()
    }

    package func run() async {
        // Said once, before any poll: which trust lineage this build actually
        // verifies against, asked of the verifier itself rather than of any
        // proxy for it. macos-agent#47 was a daemon compiled for the production
        // lineage inside a package labelled `test`, and every signal the system
        // emitted agreed with the label.
        logger.record(
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .endpointUpdateTrustLineage,
                lineage: BrewMDMDaemonEndpointUpdateSignatureVerifier().trustLineage
                    == .testOnly ? .testOnly : .production
            )
        )
        logger.record(.init(
            component: .daemon,
            event: .endpointUpdateAssessor,
            gatekeeper: .darwinSecurityAssessment,
            metadataReader: .xar
        ))
        logger.record(.init(
            component: .daemon,
            event: .endpointUpdateTarget,
            packageIdentifier: target.packageIdentifier,
            developerTeamIdentifier: target.developerTeamIdentifier,
            agentVersion: target.agentVersion,
            macOSVersion: target.macOSVersion
        ))
        while !Task.isCancelled {
            var pollAfterSeconds = UInt64(
                EndpointUpdateRolloutLimitsV1.assignmentPollIntervalFloorSeconds
            )
            do {
                pollAfterSeconds = try await runOnce()
            } catch is CancellationError {
                return
            } catch {
                // Delivery and assessment are fail-closed. The generated poll
                // floor prevents a bad assignment or transient failure from
                // becoming a hot loop. The decision is unchanged; only the
                // silence is. Fail-closed is correct, silent fail-closed is
                // not -- every rejection used to look exactly like a healthy
                // endpoint with nothing to do (macos-agent#39).
                let floor = await logAndReportSwallowedEndpointUpdateFailure(
                    error,
                    logger: logger,
                    pollAfterSeconds: pollAfterSeconds
                ) {
                    manifestID, stage, cause in
                    let origin = try await custodian.reportingOrigin()
                    try await BrewMDMAuthenticatedDeviceRequest(sessionAcquirer: custodian).perform {
                        credential in
                        let transport = try BrewMDMDaemonEndpointUpdateTransport(
                            baseOrigin: origin,
                            credential: credential
                        )
                        try await EndpointUpdateDeliveryClient(transport: transport).reportRefusal(
                            manifestID: manifestID,
                            stage: stage,
                            cause: cause
                        )
                    }
                }
                pollAfterSeconds = DaemonRetryDelay.seconds(floor)
            }
            do {
                try await Task.sleep(for: .seconds(Int64(pollAfterSeconds)))
            } catch {
                return
            }
        }
    }

    /// Tags whatever `body` throws with the phase it was thrown from, so the one
    /// catch in `run()` can name it. `CancellationError` passes through
    /// untagged: shutdown is not a failure and must stay distinguishable.
    private func attributing<Result>(
        _ stage: BrewMDMEndpointLogStage,
        _ body: () async throws -> Result
    ) async throws -> Result {
        do {
            return try await body()
        } catch let error as BrewMDMEndpointUpdatePollStagedError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BrewMDMEndpointUpdatePollStagedError(stage: stage, underlying: error)
        }
    }

    @discardableResult
    package func runOnce() async throws -> UInt64 {
        try Task.checkCancellation()
        let origin = try await attributing(.session) { try await custodian.reportingOrigin() }
        return try await BrewMDMAuthenticatedDeviceRequest(
            sessionAcquirer: custodian
        ).perform { credential in
            let transport = try BrewMDMDaemonEndpointUpdateTransport(
                baseOrigin: origin,
                credential: credential
            )
            await refreshDiagnostics(using: transport)
            await synchronizeBrewConfiguration(using: transport)
            let verifier = BrewMDMDaemonEndpointUpdateSignatureVerifier()
            let stager = EndpointUpdateStager(
                store: stagingStore,
                verifier: verifier,
                target: target,
                now: now
            )
            let journal = EndpointUpdateReceiptJournal(
                store: receiptStore,
                client: EndpointUpdateDeliveryClient(transport: transport),
                terminalCleanup: {
                    try stager.clear()
                    try failureStore.clear()
                }
            )
            try await attributing(.receiptDrain) { try await journal.drain() }
            _ = try await attributing(.terminalReconcile) {
                try await EndpointUpdateTerminalOutcomeComposition(
                    stager: stager,
                    failureStore: failureStore,
                    installedReleaseVersion: { installedReleaseVersion }
                ).reconcile(with: journal)
            }
            return try await attributing(.staging) {
                try await EndpointUpdateStagingComposition(
                    httpTransport: transport,
                    packageTransport: transport,
                    stager: stager,
                    assessor: assessor,
                    receiptStore: receiptStore
                ).runOnce()
            }
        }
    }

    /// A valid document remains effective through refresh failure only until
    /// its mandatory absolute expiry, which every sibling evaluates locally.
    private func refreshDiagnostics(using transport: BrewMDMDaemonEndpointUpdateTransport) async {
        do {
            let response = try await transport.diagnosticsConfiguration()
            _ = DarwinDiagnosticsLevelRefresh(store: diagnosticsStore, now: now).refresh {
                guard response.statusCode == 200,
                      response.contentType == "application/json",
                      response.contentEncoding == nil,
                      response.cacheControl == "no-store"
                else { throw BrewMDMDaemonEndpointUpdateTransportError.invalidResponse }
                return response.body
            }
        } catch {
            _ = DarwinDiagnosticsLevelRefresh(store: diagnosticsStore, now: now).refresh {
                throw error
            }
        }
    }

    /// Configuration convergence is retried on the next poll and must never
    /// prevent update receipt draining or staging.
    private func synchronizeBrewConfiguration(
        using transport: BrewMDMDaemonEndpointUpdateTransport
    ) async {
        do {
            try await HomebrewConfigurationSynchronizer().synchronize(
                fetch: { try await transport.brewConfiguration() },
                acknowledge: { revision, digest in
                    try await transport.acknowledgeBrewConfiguration(
                        revision: revision,
                        digest: digest
                    )
                },
                reportEffective: { document in
                    try await transport.reportEffectiveBrewConfiguration(document)
                }
            )
        } catch {
            // Persistence, acknowledgement, and reporting are distinct facts.
            // An incomplete convergence is retried from fetch on the next poll.
        }
    }
}

/// Logs the original decision before attempting its best-effort report. The
/// report is intentionally isolated: a transport failure must not become a
/// second diagnostic that replaces the refusal it was trying to describe.
@discardableResult
package func logAndReportSwallowedEndpointUpdateFailure(
    _ error: Error,
    logger: any BrewMDMEndpointLogging,
    pollAfterSeconds: UInt64 = UInt64(
        EndpointUpdateRolloutLimitsV1.assignmentPollIntervalFloorSeconds
    ),
    report: @Sendable (String, EndpointUpdateFailureStageV1, EndpointUpdateFailureCauseV1) async throws -> Void
) async -> UInt64 {
    let diagnostic = BrewMDMEndpointUpdatePollDiagnostic(error: error)
    logger.record(diagnostic.record)
    guard let manifestID = diagnostic.manifestID, let failure = diagnostic.wireFailure else {
        return pollAfterSeconds
    }
    do {
        try await report(manifestID, failure.stage, failure.cause)
    } catch {
        // Reporting is best effort and must never re-enter the diagnostic.
    }
    return pollAfterSeconds
}

struct BrewMDMDaemonEndpointUpdateTransport:
    EndpointUpdateHTTPTransport,
    EndpointUpdatePackageTransport,
    Sendable
{
    private let baseOrigin: URL
    private let credential: DeviceSessionCredential
    private let configureSession: @Sendable (URLSessionConfiguration) -> Void

    init(
        baseOrigin: URL,
        credential: DeviceSessionCredential,
        configureSession: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in }
    ) throws {
        guard Self.isExactHTTPSOrigin(baseOrigin) else {
            throw BrewMDMDaemonEndpointUpdateTransportError.invalidRequest
        }
        self.baseOrigin = baseOrigin
        self.credential = credential
        self.configureSession = configureSession
    }

    func send(_ request: EndpointUpdateHTTPRequest) async throws -> EndpointUpdateHTTPResponse {
        let urlRequest = try makeRequest(request)
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let response = response as? HTTPURLResponse else {
            throw BrewMDMDaemonEndpointUpdateTransportError.invalidResponse
        }
        if response.statusCode == 401 {
            throw EndpointUpdateAuthenticationError.unauthorized
        }
        var body = Data()
        if response.expectedContentLength > EndpointUpdateLimitsV1.outerIngressBytes {
            throw BrewMDMDaemonEndpointUpdateTransportError.responseTooLarge
        }
        for try await byte in bytes {
            guard body.count < EndpointUpdateLimitsV1.outerIngressBytes else {
                throw BrewMDMDaemonEndpointUpdateTransportError.responseTooLarge
            }
            body.append(byte)
        }
        return EndpointUpdateHTTPResponse(
            statusCode: response.statusCode,
            contentType: response.value(forHTTPHeaderField: "Content-Type"),
            contentEncoding: response.value(forHTTPHeaderField: "Content-Encoding"),
            cacheControl: response.value(forHTTPHeaderField: "Cache-Control"),
            body: body
        )
    }

    func diagnosticsConfiguration() async throws -> EndpointUpdateHTTPResponse {
        try await sendRequest(
            method: "GET",
            path: "/agent/v1/diagnostics/configuration",
            responseLimit: AgentDiagnosticsLimitsV1.outerIngressBytes
        )
    }

    func brewConfiguration() async throws -> Data {
        let response = try await sendRequest(
            method: "GET",
            path: "/agent/v1/brew-configuration/effective",
            responseLimit: BrewConfigurationLimitsV1.outerIngressBytes
        )
        guard response.statusCode == 200,
              response.contentType == "application/json",
              response.contentEncoding == nil,
              response.cacheControl == "no-store"
        else { throw BrewMDMDaemonEndpointUpdateTransportError.invalidResponse }
        return response.body
    }

    func acknowledgeBrewConfiguration(revision: UInt64, digest: String) async throws {
        let body = Data("{\"revision\":\(revision),\"digest\":\"\(digest)\"}".utf8)
        try await postBrewConfiguration(
            path: "/agent/v1/brew-configuration/acknowledgements",
            body: body
        )
    }

    func reportEffectiveBrewConfiguration(_ document: BrewConfigurationV1) async throws {
        try await postBrewConfiguration(
            path: "/agent/v1/brew-configuration/effective",
            body: try HomebrewConfigurationCodec.encode(document)
        )
    }

    private func postBrewConfiguration(path: String, body: Data) async throws {
        guard body.count <= BrewConfigurationLimitsV1.outerIngressBytes else {
            throw BrewMDMDaemonEndpointUpdateTransportError.invalidRequest
        }
        let response = try await sendRequest(
            method: "POST",
            path: path,
            contentType: "application/json",
            body: body,
            responseLimit: BrewConfigurationLimitsV1.outerIngressBytes
        )
        guard response.statusCode == 204, response.body.isEmpty,
              response.contentEncoding == nil
        else { throw BrewMDMDaemonEndpointUpdateTransportError.invalidResponse }
    }

    private func sendRequest(
        method: String,
        path: String,
        contentType: String? = nil,
        body: Data? = nil,
        responseLimit: Int
    ) async throws -> EndpointUpdateHTTPResponse {
        let urlRequest = try makeRequest(
            method: method,
            path: path,
            contentType: contentType,
            body: body
        )
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let response = response as? HTTPURLResponse else {
            throw BrewMDMDaemonEndpointUpdateTransportError.invalidResponse
        }
        if response.statusCode == 401 { throw EndpointUpdateAuthenticationError.unauthorized }
        var body = Data()
        guard response.expectedContentLength <= responseLimit else {
            throw BrewMDMDaemonEndpointUpdateTransportError.responseTooLarge
        }
        for try await byte in bytes {
            guard body.count < responseLimit else {
                throw BrewMDMDaemonEndpointUpdateTransportError.responseTooLarge
            }
            body.append(byte)
        }
        return EndpointUpdateHTTPResponse(
            statusCode: response.statusCode,
            contentType: response.value(forHTTPHeaderField: "Content-Type"),
            contentEncoding: response.value(forHTTPHeaderField: "Content-Encoding"),
            cacheControl: response.value(forHTTPHeaderField: "Cache-Control"),
            body: body
        )
    }

    func get(path: String) async throws -> EndpointUpdatePackageResponse {
        let request = try makeRequest(method: "GET", path: path, contentType: nil, body: nil)
        let session = makeSession()
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else {
                session.invalidateAndCancel()
                throw BrewMDMDaemonEndpointUpdateTransportError.invalidResponse
            }
            if response.statusCode == 401 {
                session.invalidateAndCancel()
                throw EndpointUpdateAuthenticationError.unauthorized
            }
            let source = BrewMDMDaemonEndpointUpdateByteSource(
                session: session,
                iterator: bytes.makeAsyncIterator()
            )
            return EndpointUpdatePackageResponse(
                head: EndpointUpdatePackageResponseHead(
                    status: response.statusCode,
                    contentType: response.value(forHTTPHeaderField: "Content-Type"),
                    contentEncoding: response.value(forHTTPHeaderField: "Content-Encoding"),
                    cacheControl: response.value(forHTTPHeaderField: "Cache-Control"),
                    contentLength: Self.canonicalContentLength(response),
                    redirected: false
                ),
                body: AsyncThrowingStream(unfolding: { try await source.nextChunk() })
            )
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    private func makeRequest(_ request: EndpointUpdateHTTPRequest) throws -> URLRequest {
        switch request.method {
        case .get:
            guard request.contentType == nil, request.body == nil else {
                throw BrewMDMDaemonEndpointUpdateTransportError.invalidRequest
            }
            return try makeRequest(
                method: "GET",
                path: request.path,
                contentType: nil,
                body: nil
            )
        case .post:
            guard request.contentType == "application/json",
                  let body = request.body,
                  body.count <= EndpointUpdateLimitsV1.outerIngressBytes
            else {
                throw BrewMDMDaemonEndpointUpdateTransportError.invalidRequest
            }
            return try makeRequest(
                method: "POST",
                path: request.path,
                contentType: request.contentType,
                body: body
            )
        }
    }

    private func makeRequest(
        method: String,
        path: String,
        contentType: String?,
        body: Data?
    ) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: baseOrigin)?.absoluteURL,
              path.utf8.first == 0x2F,
              url.path.utf8.elementsEqual(path.utf8),
              url.query == nil,
              url.fragment == nil,
              url.scheme == baseOrigin.scheme,
              url.host == baseOrigin.host,
              url.port == baseOrigin.port,
              url.user == nil,
              url.password == nil
        else {
            throw BrewMDMDaemonEndpointUpdateTransportError.invalidRequest
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = body
        // The update client refuses any reply that carries a Content-Encoding.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let token = credential.withUnsafeBytes {
            Data($0).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func canonicalContentLength(_ response: HTTPURLResponse) -> UInt64? {
        guard let value = response.value(forHTTPHeaderField: "Content-Length"),
              !value.isEmpty,
              value.allSatisfy({ $0.isASCII && $0.isNumber }),
              let parsed = UInt64(value),
              String(parsed) == value
        else {
            return nil
        }
        return parsed
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configureSession(configuration)
        return URLSession(
            configuration: configuration,
            delegate: BrewMDMDaemonEndpointUpdateRedirectDenyingDelegate(),
            delegateQueue: nil
        )
    }

    private static func isExactHTTPSOrigin(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/"
        else {
            return false
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.path = ""
        return components?.url?.absoluteString == url.absoluteString
            || components?.url?.appendingPathComponent("").absoluteString == url.absoluteString
    }
}

private actor BrewMDMDaemonEndpointUpdateByteSource {
    private let session: URLSession
    private var iterator: URLSession.AsyncBytes.Iterator
    private var reading = false

    init(session: URLSession, iterator: URLSession.AsyncBytes.Iterator) {
        self.session = session
        self.iterator = iterator
    }

    deinit {
        session.invalidateAndCancel()
    }

    func nextChunk() async throws -> Data? {
        guard !reading else {
            throw BrewMDMDaemonEndpointUpdateTransportError.invalidResponse
        }
        reading = true
        defer { reading = false }
        var localIterator = iterator
        var chunk = Data()
        chunk.reserveCapacity(EndpointUpdateLimitsV1.outerIngressBytes)
        while chunk.count < EndpointUpdateLimitsV1.outerIngressBytes {
            guard let byte = try await localIterator.next() else {
                iterator = localIterator
                session.finishTasksAndInvalidate()
                return chunk.isEmpty ? nil : chunk
            }
            chunk.append(byte)
        }
        iterator = localIterator
        return chunk
    }
}

private final class BrewMDMDaemonEndpointUpdateRedirectDenyingDelegate:
    NSObject,
    URLSessionTaskDelegate,
    @unchecked Sendable
{
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private enum BrewMDMDaemonEndpointUpdateTransportError: Error, Sendable {
    case invalidRequest
    case invalidResponse
    case responseTooLarge
}
