import BrewMDMBuild
import BrewMDMXPC
import Darwin
import Foundation

public enum BrewMDMDiagnosticsLevel: String, Equatable, Sendable, CaseIterable {
    case error
    case info
    case debug
}

public struct BrewMDMDiagnosticsLogCapture: Equatable, Sendable {
    public let level: BrewMDMDiagnosticsLevel
    public let text: String

    public init(level: BrewMDMDiagnosticsLevel, text: String) {
        self.level = level
        self.text = text
    }
}

public struct BrewMDMDiagnosticsBundleVersions: Equatable, Sendable {
    public let agentVersion: String
    public let cliVersion: String
    public let appVersion: String
    public let daemonVersion: String
    public let protocolRevision: String
    public let operatingSystem: String

    public init(
        agentVersion: String,
        cliVersion: String,
        appVersion: String,
        daemonVersion: String,
        protocolRevision: String,
        operatingSystem: String
    ) {
        self.agentVersion = agentVersion
        self.cliVersion = cliVersion
        self.appVersion = appVersion
        self.daemonVersion = daemonVersion
        self.protocolRevision = protocolRevision
        self.operatingSystem = operatingSystem
    }

    public static func current() -> Self {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "unavailable"
        return Self(
            agentVersion: "not-supplied",
            cliVersion: version,
            appVersion: "not-supplied",
            daemonVersion: "not-supplied",
            protocolRevision: BrewMDMAgentBuild.compiledProtocolRevision,
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString
        )
    }
}

/// A single, text support artifact. The fields are deliberately assembled
/// here rather than serializing arbitrary daemon or filesystem data.
public struct BrewMDMDiagnosticsBundle: Equatable, Sendable {
    public static let filename = "brewmdm-diagnostics.txt"
    public static let exclusionList = [
        "enrollment codes and verification URLs",
        "device, instance, operation, request and session identifiers",
        "policy contents, package inventory and raw command output",
        "administrator contact details and user names",
        "credentials, tokens, private keys and environment variables",
        "arbitrary filesystem paths and other personal data",
    ]

    public let generatedAt: UInt64
    public let diagnosticsLevel: BrewMDMDiagnosticsLevel
    public let recentAgentLogs: String
    public let appliedPolicyRevisionID: String
    public let versions: BrewMDMDiagnosticsBundleVersions

    private let statusLines: [String]
    private let reportedDaemonVersion: String?
    private let policyState: BrewMDMDaemonPolicyState?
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
        self.generatedAt = generatedAt
        self.diagnosticsLevel = diagnosticsLevel
        let sanitizedLog = Self.sanitizedLogText(recentAgentLogs)
        self.recentAgentLogs = sanitizedLog
        self.appliedPolicyRevisionID = Self.sanitizedRevision(appliedPolicyRevisionID)
        self.versions = versions
        self.statusLines = Self.statusLines(for: snapshot) + BrewMDMDiagnosticMetadata.statusLines(snapshot)
        self.reportedDaemonVersion = snapshot?.daemonVersion
        self.policyState = policyState
        self.enrollmentGuidance = Self.enrollmentGuidance(state: snapshot?.state, log: sanitizedLog)
    }

    public var artifact: String {
        var lines = [
            "BrewMDM diagnostics bundle v1",
            "generated-at: \(generatedAt)",
            "diagnostics-level: \(diagnosticsLevel.rawValue)",
            "",
            "[status snapshot]",
        ]
        lines.append(contentsOf: statusLines)
        lines += [
            "",
            "[applied policy]",
            "revision-id: \(appliedPolicyRevisionID)",
            "policy-state: \(policyState?.rawValue ?? "not-supplied")",
            "",
            "[versions]",
            "export-source: cli",
            "agent-version: \(BrewMDMDiagnosticMetadata.version(versions.agentVersion))",
            "cli-version: \(BrewMDMDiagnosticMetadata.version(versions.cliVersion))",
            "app-version: \(BrewMDMDiagnosticMetadata.version(versions.appVersion))",
            "daemon-version: \(BrewMDMDiagnosticMetadata.version(reportedDaemonVersion ?? versions.daemonVersion))",
            "protocol-revision: \(BrewMDMDiagnosticMetadata.revision(versions.protocolRevision))",
            "operating-system: \(BrewMDMDiagnosticMetadata.operatingSystem(versions.operatingSystem))",
            "",
            "[recent agent logs]",
            recentAgentLogs.isEmpty ? "unavailable" : recentAgentLogs,
        ]
        if let enrollmentGuidance { lines += ["", "[enrollment guidance]", enrollmentGuidance] }
        lines += ["", "[excluded from this artifact]"]
        lines.append(contentsOf: Self.exclusionList.map { "- \($0)" })
        return lines.joined(separator: "\n") + "\n"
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

    private static func statusLines(for snapshot: BrewMDMDaemonStatusSnapshot?) -> [String] {
        [
            "connection: \(snapshot == nil ? "disconnected" : "connected")",
            "state: \(snapshot?.state.rawValue ?? "unavailable")",
            "server-reachability: not-tested",
            "snapshot-stale: not-supplied",
            "build-variant: \(snapshot?.buildVariant.rawValue ?? BrewMDMAgentBuild.variant.rawValue)",
            "compliance: \(snapshot?.compliance.rawValue ?? "not-supplied")",
            "blocking-reason: \(snapshot?.blockingReason?.rawValue ?? "not-supplied")",
            "last-check-in-at: \(snapshot?.lastCheckInAt.map(String.init) ?? "not-supplied")",
            "active-operation-state: \(snapshot?.activeOperation?.state.rawValue ?? "not-supplied")",
            "recent-operation-state: \(snapshot?.recentOperation?.state.rawValue ?? "not-supplied")",
            "endpoint-log-stream-state: \(snapshot?.endpointLogStream.state.rawValue ?? "not-supplied")",
            "endpoint-log-stream-health: \(snapshot?.endpointLogStream.deliveryHealth.rawValue ?? "not-supplied")",
            "endpoint-log-stream-last-acknowledged-sequence: \(snapshot?.endpointLogStream.lastAcknowledgedSequenceString ?? "not-supplied")",
        ]
    }

    private static func sanitizedRevision(_ value: String?) -> String {
        guard let value, !value.isEmpty, value.utf8.count <= 128,
              value.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) })
        else { return "unavailable" }
        return value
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
        return BrewMDMDiagnosticsLogCapture(
            level: BrewMDMDiagnosticsLevel(rawValue: excerpt.level.rawValue) ?? .info,
            text: excerpt.text
        )
    }
}
