import BrewMDMXPC
import Darwin
import Foundation

/// The daemon's diagnostics vocabulary as presented by the CLI.
public typealias BrewMDMDiagnosticsLevel = BrewMDMDaemonDiagnosticsLevel

/// Version inputs for the CLI support artifact.
public typealias BrewMDMDiagnosticsBundleVersions = BrewMDMDiagnosticsExportVersions

public struct BrewMDMDiagnosticsLogCapture: Equatable, Sendable {
    public let level: BrewMDMDiagnosticsLevel
    public let text: String

    public init(level: BrewMDMDiagnosticsLevel, text: String) {
        self.level = level
        self.text = text
    }
}

/// The CLI's diagnostic export uses the daemon snapshot directly and can provide setup guidance.
public struct BrewMDMDiagnosticsBundle: Equatable, Sendable {
    public static let filename = BrewMDMDiagnosticsBundleFormat.filename
    public static let exclusionList = BrewMDMDiagnosticsBundleFormat.exclusionList

    public var generatedAt: UInt64 { format.generatedAt }
    public var diagnosticsLevel: BrewMDMDiagnosticsLevel { format.diagnosticsLevel }
    public var recentAgentLogs: String { format.recentAgentLogs }
    public var appliedPolicyRevisionID: String { format.appliedPolicyRevisionID }
    public var versions: BrewMDMDiagnosticsBundleVersions { format.versions }

    private let format: BrewMDMDiagnosticsBundleFormat
    private let status: BrewMDMDiagnosticsBundleFormat.Status
    private let enrollmentGuidance: String?

    public init(
        snapshot: BrewMDMDaemonStatusSnapshot?,
        diagnosticsLevel: BrewMDMDiagnosticsLevel,
        recentAgentLogs: String,
        appliedPolicyRevisionID: String?,
        generatedAt: UInt64,
        versions: BrewMDMDiagnosticsBundleVersions,
        policyState: BrewMDMDaemonPolicyState? = nil
    ) {
        let format = BrewMDMDiagnosticsBundleFormat(
            generatedAt: generatedAt,
            diagnosticsLevel: diagnosticsLevel,
            recentAgentLogs: recentAgentLogs,
            appliedPolicyRevisionID: appliedPolicyRevisionID,
            versions: versions,
            policyState: policyState
        )
        self.format = format
        self.status = .init(
            snapshot: snapshot,
            connected: snapshot != nil,
            state: snapshot?.state.rawValue ?? "unavailable",
            isSnapshotStale: nil
        )
        self.enrollmentGuidance = Self.enrollmentGuidance(state: snapshot?.state, log: format.recentAgentLogs)
    }

    public var artifact: String {
        format.render(source: .cli, status: status, enrollmentGuidance: enrollmentGuidance)
    }

    private static func enrollmentGuidance(state: BrewMDMDaemonStatusState?, log: String) -> String? {
        guard state == .starting || state == .failedClosed,
            log.split(separator: "\n").contains(
                "event=enrollment-refused cause=enrollment-split-origin-claim-not-found")
        else { return nil }
        return "A recent interactive enrollment request returned 404 at the configured device origin, "
            + "which is separate from the browser approval origin. "
            + "If your deployment does not allow interactive enrollment on the device origin, ask your administrator "
            + "to give this Mac an enrolment token, in a protected file or a configuration profile, as the "
            + "Mode 1 integration kit describes. Otherwise, ask them to check the device origin and enrollment route."
    }

    /// Keeps only the closed log vocabulary emitted by the agent logger. The daemon already redacts the
    /// excerpt it sends; the bundle applies the same rule again before anything reaches the artifact.
    public static func sanitizedLogText(_ value: String) -> String {
        BrewMDMDiagnosticsLogRedaction.redacted(value)
    }
}

public struct BrewMDMDiagnosticsBundleCLI: Sendable {
    public typealias LogCollector = @Sendable () async -> BrewMDMDiagnosticsLogCapture

    private let client: any BrewMDMDaemonStatusRequesting
    private let collectLogs: LogCollector?
    private let now: @Sendable () -> UInt64
    private let versions: BrewMDMDiagnosticsBundleVersions

    public init(
        client: any BrewMDMDaemonStatusRequesting,
        collectLogs: LogCollector? = nil,
        now: @escaping @Sendable () -> UInt64 = {
            UInt64(max(0, Date().timeIntervalSince1970.rounded(.down)))
        },
        versions: BrewMDMDiagnosticsBundleVersions = .current()
    ) {
        self.client = client
        self.collectLogs = collectLogs
        self.now = now
        self.versions = versions
    }

    public func run() async -> BrewMDMEnrollmentStatusCLIResult {
        let snapshot = try? await client.status()
        let requester = client as? any BrewMDMDaemonDiagnosticsLogRequesting
        let diagnostics = try? await requester?.diagnostics()
        let logs: BrewMDMDiagnosticsLogCapture
        if let collectLogs {
            logs = await collectLogs()
        } else {
            logs = BrewMDMDiagnosticsLogCollector.capture(diagnostics?.log)
        }
        let bundle = BrewMDMDiagnosticsBundle(
            snapshot: snapshot,
            diagnosticsLevel: logs.level,
            recentAgentLogs: logs.text,
            appliedPolicyRevisionID: diagnostics?.appliedPolicyRevision.map(String.init),
            generatedAt: now(),
            versions: versions,
            policyState: diagnostics?.policyState
        )
        return BrewMDMEnrollmentStatusCLIResult(
            standardOutput: bundle.artifact,
            exitStatus: EXIT_SUCCESS
        )
    }
}

/// Asks the daemon status XPC for the bounded, redacted log excerpt and its diagnostics level. The CLI
/// never launches a process or reads the service home for this: a client that cannot supply an excerpt, or
/// any failure, yields an empty excerpt at the default level.
public enum BrewMDMDiagnosticsLogCollector {
    public static func collect(from client: any BrewMDMDaemonStatusRequesting) async
        -> BrewMDMDiagnosticsLogCapture
    {
        guard let requester = client as? any BrewMDMDaemonDiagnosticsLogRequesting else {
            return BrewMDMDiagnosticsLogCapture(level: .info, text: "")
        }
        return await collect(using: requester)
    }

    public static func collect(
        using requester: any BrewMDMDaemonDiagnosticsLogRequesting
    ) async -> BrewMDMDiagnosticsLogCapture {
        capture(try? await requester.diagnosticsLog())
    }

    fileprivate static func capture(_ excerpt: BrewMDMDaemonDiagnosticsLogExcerpt?) -> BrewMDMDiagnosticsLogCapture {
        guard let excerpt else { return BrewMDMDiagnosticsLogCapture(level: .info, text: "") }
        return BrewMDMDiagnosticsLogCapture(level: excerpt.level, text: excerpt.text)
    }
}
