import BrewMDMBuild
import BrewMDMXPC
import CryptoKit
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

    public init(
        snapshot: BrewMDMDaemonStatusSnapshot?,
        diagnosticsLevel: BrewMDMDiagnosticsLevel,
        recentAgentLogs: String,
        appliedPolicyRevisionID: String?,
        generatedAt: UInt64,
        versions: BrewMDMDiagnosticsBundleVersions
    ) {
        self.generatedAt = generatedAt
        self.diagnosticsLevel = diagnosticsLevel
        self.recentAgentLogs = Self.sanitizedLogText(recentAgentLogs)
        self.appliedPolicyRevisionID = Self.sanitizedRevision(appliedPolicyRevisionID)
        self.versions = versions
        self.statusLines = Self.statusLines(for: snapshot)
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
            "",
            "[versions]",
            "agent-version: \(Self.safeValue(versions.agentVersion))",
            "cli-version: \(Self.safeValue(versions.cliVersion))",
            "app-version: \(Self.safeValue(versions.appVersion))",
            "daemon-version: \(Self.safeValue(versions.daemonVersion))",
            "protocol-revision: \(Self.safeValue(versions.protocolRevision))",
            "operating-system: \(Self.safeValue(versions.operatingSystem))",
            "",
            "[recent agent logs]",
            recentAgentLogs.isEmpty ? "unavailable" : recentAgentLogs,
            "",
            "[excluded from this artifact]",
        ]
        lines.append(contentsOf: Self.exclusionList.map { "- \($0)" })
        return lines.joined(separator: "\n") + "\n"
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

    private static func safeValue(_ value: String) -> String {
        guard !value.isEmpty, value.utf8.count <= 256,
              value.unicodeScalars.allSatisfy({
                  (0x20...0x7E).contains($0.value) && $0 != "\n" && $0 != "\r"
              })
        else { return "unavailable" }
        return value
    }
}

public struct BrewMDMDiagnosticsBundleCLI: Sendable {
    public typealias LogCollector = @Sendable () async -> BrewMDMDiagnosticsLogCapture
    public typealias PolicyRevisionReader = @Sendable () -> String?

    private let client: any BrewMDMDaemonStatusRequesting
    private let collectLogs: LogCollector?
    private let policyRevisionID: PolicyRevisionReader
    private let now: @Sendable () -> UInt64
    private let versions: BrewMDMDiagnosticsBundleVersions

    public init(
        client: any BrewMDMDaemonStatusRequesting,
        collectLogs: LogCollector? = nil,
        policyRevisionID: @escaping PolicyRevisionReader = BrewMDMPolicyRevisionReader.current,
        now: @escaping @Sendable () -> UInt64 = {
            UInt64(max(0, Date().timeIntervalSince1970.rounded(.down)))
        },
        versions: BrewMDMDiagnosticsBundleVersions = .current()
    ) {
        self.client = client
        self.collectLogs = collectLogs
        self.policyRevisionID = policyRevisionID
        self.now = now
        self.versions = versions
    }

    public func run() async -> BrewMDMEnrollmentStatusCLIResult {
        let snapshot = try? await client.status()
        let logs: BrewMDMDiagnosticsLogCapture
        if let collectLogs {
            logs = await collectLogs()
        } else {
            logs = await BrewMDMDiagnosticsLogCollector.collect(from: client)
        }
        let bundle = BrewMDMDiagnosticsBundle(
            snapshot: snapshot,
            diagnosticsLevel: logs.level,
            recentAgentLogs: logs.text,
            appliedPolicyRevisionID: policyRevisionID(),
            generatedAt: now(),
            versions: versions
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
        guard let excerpt = try? await requester.diagnosticsLog() else {
            return BrewMDMDiagnosticsLogCapture(level: .info, text: "")
        }
        return BrewMDMDiagnosticsLogCapture(
            level: BrewMDMDiagnosticsLevel(rawValue: excerpt.level.rawValue) ?? .info,
            text: excerpt.text
        )
    }
}

public enum BrewMDMPolicyRevisionReader {
    public static func current() -> String? {
        guard let data = try? Data(
            contentsOf: URL(fileURLWithPath: "/private/var/db/brewmdm/policy-trust-state.v2")
        ), data.count >= 42, data.count <= 1_000_000 else { return nil }
        return revision(from: data)
    }

    static func revision(from data: Data) -> String? {
        guard data.count >= 42, data.count <= 1_000_000 else { return nil }
        let digestBytes = 32
        let outerMagic = Data("BMDMPTS2".utf8)
        let recordMagic = Data("BMDMPS02".utf8)
        let outerHeaderBytes = outerMagic.count + MemoryLayout<UInt32>.size
        guard data.count >= outerHeaderBytes + recordMagic.count + 2 + digestBytes else { return nil }

        let digestOffset = data.count - digestBytes
        let body = data.prefix(digestOffset)
        guard Data(SHA256.hash(data: body)) == data.suffix(digestBytes),
              body.prefix(outerMagic.count) == outerMagic
        else { return nil }

        let recordLength = UInt32(body[8]) << 24
            | UInt32(body[9]) << 16
            | UInt32(body[10]) << 8
            | UInt32(body[11])
        guard Int(recordLength) == body.count - outerHeaderBytes else { return nil }
        let recordStart = outerHeaderBytes
        let recordEnd = recordStart + Int(recordLength)
        let record = Data(body[recordStart..<recordEnd])
        guard record.count >= 10,
              record.prefix(recordMagic.count) == recordMagic,
              record[8] == 2,
              record[9] == 14
        else { return nil }

        var offset = 10
        var effectiveRevision: UInt64?
        for expectedTag in UInt8(1)...UInt8(14) {
            guard record.count - offset >= 5, record[offset] == expectedTag else { return nil }
            let length = UInt32(record[offset + 1]) << 24
                | UInt32(record[offset + 2]) << 16
                | UInt32(record[offset + 3]) << 8
                | UInt32(record[offset + 4])
            offset += 5
            guard Int(length) <= record.count - offset else { return nil }
            if expectedTag == 8, length == 8 {
                var value: UInt64 = 0
                for byte in record[offset..<(offset + Int(length))] {
                    value = (value << 8) | UInt64(byte)
                }
                effectiveRevision = value
            }
            offset += Int(length)
        }
        guard offset == record.count else { return nil }
        return effectiveRevision.map { String($0) }
    }
}
