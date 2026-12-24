import BrewMDMInventoryCollector
import BrewMDMLogging
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation

package actor HomebrewInventoryPublicationPublisher {
    package typealias Reporter = @Sendable (Data?) async throws -> Data?
    package typealias SecondaryReporter = @Sendable () async throws -> Void

    private let report: Reporter
    private let dependencyEdgesReport: SecondaryReporter
    private let customAttributeReport: SecondaryReporter
    private let statusStore: BrewMDMDaemonStatusStore
    private let logger: any BrewMDMEndpointLogging
    private let now: @Sendable () -> UInt64
    private var active: PublicationRequest?
    private var pending: PublicationRequest?
    private var lastSuccessfulSignature: Data?
    private enum Artifact { case edges, attributes }
    private var unfinished: Set<Artifact> = []
    private var retry = ScanRetry()

    // Count periodic ticks, independent of wall-clock corrections. Recheck once
    // on the next scan in case collection raced an install, then every 2, 4
    // and at most 8 scans. Never treat a divergent scan as an acknowledgement.
    private struct ScanRetry {
        var observed: Data?
        var reported: Data?
        var interval = 1
        var skips = 0

        mutating func schedule(observed: Data, reported: Data) {
            interval = self.observed == observed && self.reported == reported ? min(8, interval * 2) : 1
            self.observed = observed
            self.reported = reported
            skips = interval - 1
        }
    }

    private struct PublicationRequest: Sendable {
        let signature: Data?
    }

    package init(
        report: @escaping Reporter,
        dependencyEdgesReport: @escaping SecondaryReporter = {},
        customAttributeReport: @escaping SecondaryReporter = {},
        statusStore: BrewMDMDaemonStatusStore,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger(),
        now: @escaping @Sendable () -> UInt64
    ) {
        self.report = report
        self.dependencyEdgesReport = dependencyEdgesReport
        self.customAttributeReport = customAttributeReport
        self.statusStore = statusStore
        self.logger = logger
        self.now = now
    }

    var isPublishing: Bool { active != nil }

    package func publishPeriodic(signature: Data) {
        if !isPublishing, retry.observed == signature, retry.skips > 0 {
            retry.skips -= 1
            return
        }
        publish(signature: signature)
    }

    // Enqueueing is deliberately non-blocking: result receipt handling must not wait for
    // collection or its bounded reporting retries.
    package func publish(signature: Data? = nil) {
        let request = PublicationRequest(signature: signature)
        if let signature {
            if signature == active?.signature {
                pending = request
                return
            }
            if !isPublishing, signature == lastSuccessfulSignature, unfinished.isEmpty {
                retry = ScanRetry()
                return
            }
            if signature == pending?.signature { return }
        }
        guard active == nil else {
            pending = request
            return
        }
        active = request
        Task { await drain() }
    }

    private func drain() async {
        while true {
            guard let request = active else { return }
            if let signature = request.signature, signature == lastSuccessfulSignature {
                if !unfinished.isEmpty { await publishSecondaryArtifacts() }
            } else {
                await publishSnapshot(request)
            }
            if let observed = request.signature, let reported = lastSuccessfulSignature,
               observed != reported || !unfinished.isEmpty {
                retry.schedule(observed: observed, reported: reported)
            } else {
                retry = ScanRetry()
            }
            if let reported = lastSuccessfulSignature, reported == pending?.signature {
                pending = nil
            }
            guard let next = pending else {
                active = nil
                return
            }
            pending = nil
            active = next
        }
    }

    private func publishSnapshot(_ request: PublicationRequest) async {
        // A lost reply may hide a new commit. Nothing from the previous
        // snapshot, including its dependency list, can be retried after this.
        lastSuccessfulSignature = nil
        unfinished = []
        logger.record(.init(component: .daemon, event: .inventoryCollectionTriggered))
        do {
            let reportedSignature = try await report(request.signature)
            try recordPublicationSuccess()
            logger.record(.init(component: .daemon, event: .inventoryPublished))
            if request.signature != nil { lastSuccessfulSignature = reportedSignature }
            unfinished = [.edges, .attributes]
            await publishSecondaryArtifacts()
        } catch {
            logger.record(.init(
                component: .daemon,
                event: .inventoryPublicationFailed,
                cause: Self.logCause(error)
            ))
            if let snapshot = try? BrewMDMDaemonStatusSnapshot.notConverging(
                reason: .inventoryPublicationUnavailable
            ) {
                statusStore.update(snapshot)
            }
        }
    }

    private func recordPublicationSuccess() throws {
        if statusStore.daemonStatus().blockingReason == .inventoryPublicationUnavailable {
            statusStore.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        }
        try statusStore.recordCheckIn(at: now())
    }

    private func publishSecondaryArtifacts() async {
        if unfinished.contains(.edges) {
            do {
                try await dependencyEdgesReport()
                unfinished.remove(.edges)
            } catch {
                logger.record(.init(
                    component: .daemon,
                    event: .dependencyEdgesPublicationFailed,
                    cause: Self.dependencyEdgesLogCause(error)
                ))
            }
        }
        if unfinished.contains(.attributes) {
            do {
                try await customAttributeReport()
                unfinished.remove(.attributes)
            } catch {
                logger.record(.init(
                    component: .daemon,
                    event: .customAttributePublicationFailed,
                    cause: Self.customAttributeLogCause(error)
                ))
            }
        }
    }

    private static func dependencyEdgesLogCause(
        _ error: any Error
    ) -> BrewMDMEndpointLogCause {
        switch error as? HomebrewDependencyEdgesReportError {
        case .invalidReport: .invalidDependencyReport
        case .tooManyPackages: .dependencyPackageLimitExceeded
        case .commandFailed: .dependencyCommandFailed
        case .invalidDependencyOutput: .invalidDependencyOutput
        case .collectionFailed: .dependencyCollectionFailed
        case .unavailable: .inventoryUnavailable
        case .terminal: .inventoryTerminal
        case .cancelled: .inventoryCancelled
        case nil: .unclassified
        }
    }

    private static func customAttributeLogCause(
        _ error: any Error
    ) -> BrewMDMEndpointLogCause {
        switch error as? AgentHTTPTransportError {
        case .invalidRequest: .invalidRequest
        case .invalidOrigin: .invalidOrigin
        case .transportFailed: .transportFailure
        case .cancelled: .cancelled
        case .requestTooLarge: .requestTooLarge
        case .responseTooLarge: .responseTooLarge
        case .invalidResponse: .invalidResponse
        case nil: .unclassified
        }
    }

    private static func logCause(_ error: any Error) -> BrewMDMEndpointLogCause {
        switch error as? HomebrewInventoryReportError {
        case .invalidReport: .inventoryInvalidReport
        case .requestTooLarge: .inventoryRequestTooLarge
        case .terminal: .inventoryTerminal
        case .unavailable: .inventoryUnavailable
        case .cancelled: .inventoryCancelled
        case nil:
            homebrewInventoryCollectorLogCause(error) ?? .inventoryUnavailable
        }
    }
}

package struct HomebrewInventoryCollectionLoggingBoundary: Sendable {
    private let logger: any BrewMDMEndpointLogging

    package init(logger: any BrewMDMEndpointLogging) {
        self.logger = logger
    }

    package func collect<Snapshot: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Snapshot
    ) async throws -> Snapshot {
        do {
            return try await operation()
        } catch {
            if let cause = homebrewInventoryCollectorLogCause(error) {
                logger.record(.init(
                    component: .daemon,
                    event: .inventoryCollectionFailed,
                    cause: cause
                ))
            }
            throw error
        }
    }
}

private func homebrewInventoryCollectorLogCause(
    _ error: any Error
) -> BrewMDMEndpointLogCause? {
    switch error as? HomebrewInventoryCollectorError {
    case .invalidCatalogueFormulaIdentities: .invalidCatalogueFormulaIdentities
    case .inventoryCommandFailed: .inventoryCommandFailed
    case .formulaMetadataCommandFailed: .formulaMetadataCommandFailed
    case .outdatedCommandFailed: .outdatedCommandFailed
    case .versionCommandFailed: .versionCommandFailed
    case .invalidInventorySource: .invalidInventorySource
    case .invalidInventoryProjection(let error):
        .invalidInventorySourceDiagnostic(
            "protocol-\(error.code.rawValue)"
                + (error.path.isEmpty ? "" : "-at-\(error.path.joined(separator: "-"))")
        )
    case .invalidVersionOutput: .invalidVersionOutput
    case .invalidSnapshot: .invalidSnapshot
    case nil: nil
    }
}
