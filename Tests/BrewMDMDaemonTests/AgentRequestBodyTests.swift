import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import BrewMDMXPC
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport
@testable import BrewMDMReportingTransport

/// Drives the clients that make the agent's report bodies, with synthetic input.
///
/// Nothing here reads a body from the list, so a member that a client adds, drops or renames, or a
/// value that it writes in another way, no longer equals the list.
enum AgentRequestReports {
    static let senders: [String: AgentRequestSender.Send] = [
        "homebrew-inventory": { sender, _ in
            let snapshot = try await HomebrewInventoryCollector(
                runner: AgentRequestInventory(), clock: AgentRequestInventory()
            ).collect(agentVersion: "1.0.0", catalogueFormulaIdentities: ["homebrew/core/wget"])
            _ = try await HomebrewInventoryReportClient(
                collect: { snapshot }, sessionAcquirer: sender.sessions, transport: sender.agent, sleep: { _ in }
            ).report()
        },
        "device-facts": { sender, _ in
            try await DeviceFactsReportClient(
                macOSCollector: MacOSDeviceFactsCollector(probe: facts),
                sessionAcquirer: sender.sessions, transport: sender.agent
            ).report()
        },
        "dependency-edges": { sender, _ in
            let wget = try JSONDecoder().decode(
                HomebrewFormulaIdentityV1.self, from: Data(#"{"tap":"homebrew/core","token":"wget"}"#.utf8))
            let edges = try await HomebrewDependencyEdgeCollector(
                runner: AgentRequestInventory(), clock: AgentRequestInventory()
            ).collect(formulae: [wget])
            try await HomebrewDependencyEdgesReportClient(
                collect: { edges }, sessionAcquirer: sender.sessions, transport: sender.agent
            ).report()
        },
        "custom-attribute-values": { sender, _ in
            AgentRequestStub.answer("/api/v1/agent/custom-attributes", with: """
            {"hashRevision":"brewmdm.custom-attribute-definitions/v1","revision":1,"issuedAt":"2026-08-11T12:00:00Z",\
            "definitions":[{"definitionId":"\(attribute)","name":"Studio","valueType":"string"}]}
            """)
            try await CustomAttributeReportClient.withOutputs(
                sessionAcquirer: sender.sessions, transport: sender.agent, now: { "2026-08-11T12:01:00Z" },
                outputs: { [attribute: .init(
                    valueType: .string, exitStatus: 0, standardOutput: "studio-a\n", truncated: false)] }
            ).report()
        },
        "runtime-surface-status": { sender, _ in
            await RuntimeSurfaceStatusReporter(
                sessionAcquirer: sender.sessions, transport: sender.agent,
                journal: InMemoryRuntimeSurfaceStatusJournal(), now: { 1_735_689_600_000 }
            ).recordAndDeliver(.surfacesReady)
        },
        "tap-trust-report": { sender, _ in
            let report = TapTrustApplicationReportV2(
                instanceId: item, deviceId: attempt,
                policyIdentity: .init(
                    effectiveRevision: 9, authenticatedEnvelopeDigest: AgentRequestSender.digest(1)),
                observedAt: 1_800_000_001, state: .verified,
                appliedTaps: [.init(
                    repairKey: AgentRequestSender.digest(2), remote: "https://git.example/example/tools.git")])
            try await AgentRequestSender.withDirectory { directory in
                await TapTrustReporter(
                    sessionAcquirer: sender.sessions, transport: sender.agent, directory: directory.path
                ).deliver(report)
            }
        },
        "containment-report": { sender, _ in
            _ = try await HomebrewContainmentReportClient(
                sessionAcquirer: sender.sessions, transport: sender.agent, sleep: { _ in }
            ).report(HomebrewContainmentReportV1(
                executionId: AgentRequestSender.identifier, operation: .install,
                target: .init(kind: .formula, identity: "homebrew/core/curl"), effectiveRevision: 9,
                authenticatedEnvelopeDigest: AgentRequestSender.digest(1), planDigest: AgentRequestSender.digest(2),
                preStateDigest: AgentRequestSender.digest(3), postStateDigest: AgentRequestSender.digest(4),
                outcome: .containmentBreach,
                unexpectedChanges: [
                    .init(
                        reference: .init(kind: .cask, identity: "homebrew/cask/firefox"),
                        change: .added, admission: .admitted),
                    .init(
                        reference: .init(kind: .formula, identity: "homebrew/core/curl"),
                        change: .changed, admission: .denied),
                ]))
        },
        "command-analytics": { sender, _ in
            try await AgentRequestSender.withDirectory { directory in
                await BrewCommandTelemetryReportClient(
                    recorder: recorded(BrewCommandTelemetryRecorder(directory: directory, now: clock())),
                    sessionAcquirer: sender.sessions, transport: sender.agent
                ).reportBestEffort()
            }
        },
        "command-analytics-user-origin": userOrigin,
        "command-analytics-user-origin-status": userOrigin,
        "policy-acknowledgement": { sender, _ in
            await PolicyApplicationAcknowledgementReporter(
                sessionAcquirer: sender.sessions, transport: sender.agent,
                journal: InMemoryPolicyApplicationAcknowledgementJournal(),
                now: { Date(timeIntervalSince1970: 1_786_529_730.123) },
                acknowledgementID: { AgentRequestSender.identifier }, logger: { _ in }
            ).recordAndDeliver(effectiveRevision: 42, outcome: .applied, reason: nil)
        },
        "version-lock-receipt": { sender, _ in
            await VersionLockApplicationReceiptReporter(
                sessionAcquirer: sender.sessions, transport: sender.agent,
                journal: InMemoryVersionLockApplicationReceiptJournal(),
                identity: try VersionLockReceiptIdentity(
                    instanceID: item, deviceID: attempt, keyID: attribute,
                    keyFingerprint: AgentRequestKey.fingerprint, deviceAuthorityVersion: 7),
                signingKey: AgentRequestKey(), now: { Date(timeIntervalSince1970: 1_786_529_730.123) },
                receiptID: { AgentRequestSender.identifier }, logger: { _ in }
            ).recordAndDeliver(
                assignment: try JSONDecoder().decode(VersionLockAssignmentV1.self, from: Data("""
                {"schemaId":"urn:brewmdm:protocol:version-lock-assignment:v1","schemaVersion":1,"semantic":"",\
                "requiredConsumerCapability":"\(VersionLockProtocolV1.capability)",\
                "effectiveRevision":80,"manifestDigest":"\(String(repeating: "ab", count: 32))",\
                "snapshotId":"\(item)","issuedAt":"2026-08-12T10:15:00Z"}
                """.utf8)),
                outcome: .applied, reason: nil)
        },
        "pending-app-receipt": appObservation,
        "patcher-progress-receipt": appObservation,
        "patcher-progress-receipt-v1": { sender, entry in
            AgentRequestStub.answer(entry.path, status: 400) { _ in [:] }
            try await appObservation(sender, entry)
        },
        "definition-file-receipt": { sender, _ in
            AgentRequestStub.answer("/agent/v1/app-reporting/definition-files/scope", with: """
            {"schemaId":"urn:brewmdm:protocol:definition-file-scope-page:v1","protocolVersion":1,"scopes":[\
            {"scopeId":"\(AgentRequestSender.identifier)","itemId":"\(item)","attemptId":"\(attempt)",\
            "kind":"definition-files","root":"\(DefinitionFileLocations.root)",\
            "paths":["fragments/functions.sh"],"issuedAt":\(issuedAt)}],"nextAfter":null}
            """)
            _ = try await observer(sender).reportDefinitionFilesOnce()
        },
    ]

    private static let attribute = "018f3f66-2bd9-7b70-8000-000000000001"
    private static let item = "20000000-0000-4000-8000-000000000001"
    private static let attempt = "30000000-0000-4000-8000-000000000001"
    private static let issuedAt = 1_797_140_000

    private static let userOrigin: AgentRequestSender.Send = { sender, _ in
        try await AgentRequestSender.withDirectory { directory in
            await BrewCommandUserOriginReportClient(
                recorder: recorded(.userOrigin(directory: directory, now: clock())),
                sessionAcquirer: sender.sessions, transport: sender.agent
            ).reportBestEffort(status: .available)
        }
    }

    private static func recorded(_ recorder: BrewCommandTelemetryRecorder) -> BrewCommandTelemetryRecorder {
        recorder.record(command: "install", arguments: ["ripgrep"])
        return recorder
    }

    /// Ten minutes later at each reading, for a window that the server takes.
    private static func clock() -> @Sendable () -> Date {
        let readings = Atomic(0)
        return {
            let reading = readings.add(1, ordering: .relaxed).newValue
            return Date(timeIntervalSince1970: 1_786_352_400 + 600 * TimeInterval(reading))
        }
    }

    private static let appObservation: AgentRequestSender.Send = { sender, _ in
        AgentRequestStub.answer("/agent/v1/app-reporting/scope", with: """
        {"protocolVersion":1,"scopes":[\
        {"scopeId":"\(AgentRequestSender.identifier)","itemId":"\(item)","kind":"pending-app",\
        "bundleIdentifier":"example.invalid.SampleApp","targetVersion":"1.2.0","issuedAt":\(issuedAt)},\
        {"scopeId":"\(attempt)","itemId":"30000000-0000-4000-8000-000000000002","kind":"patcher-progress",\
        "bundleIdentifier":"example.invalid.SampleApp","targetVersion":"2.3.0",\
        "expectedPatcherRelease":"1.2.3-rc+sample","patcherLabel":"sample-app","issuedAt":\(issuedAt)}],\
        "nextAfter":null}
        """)
        _ = try await observer(sender).reportOnce()
    }

    private static func observer(_ sender: AgentRequestSender) -> AppObservationReportClient {
        AppObservationReportClient(
            currentGeneration: {
                AppReportingEnrolmentGeneration(
                    origin: AgentRequestSender.origin, instanceID: attempt, deviceID: attempt, keyID: attempt,
                    deviceAuthorityVersion: 1, expectedPolicyKeyEpoch: 1)
            },
            sessionAcquirer: sender.sessions, transport: sender.agent,
            pendingAppObserver: AgentRequestApps(), patcherProgressObserver: AgentRequestApps(),
            signatureReader: AgentRequestApps(),
            definitionFileReader: AgentRequestApps(), now: { UInt64(issuedAt) + 120 }
        )
    }

    private static let facts = DeviceFactsHostProbe(
        now: { Date(timeIntervalSince1970: 1_893_585_600) },
        operatingSystem: { ("27.0.0", "26A100") },
        modelIdentifier: { "VirtualMac2,1" },
        marketingName: { nil },
        architecture: { .arm64 },
        chip: { "Apple M1 (Virtual)" },
        physicalMemoryBytes: { 8_589_934_592 },
        storage: { (68_719_476_736, nil) },
        uptimeSeconds: { 3_600 },
        locale: { "en_GB" },
        timeZone: { "Europe/London" },
        serialNumber: { nil },
        systemIntegrityProtectionEnabled: { true },
        fileVaultEnabled: { false },
        gatekeeperEnabled: { true },
        firewallEnabled: { nil },
        secureBoot: { .full },
        xprotectVersion: { "5300" },
        daemonPrivacyGrants: {
            try JSONDecoder().decode(
                DaemonPrivacyGrantsPayload.self,
                from: Data(#"{"fullDiskAccess":"granted","appManagement":"undetermined"}"#.utf8))
        },
        configurationProfiles: { nil },
        commandLineTools: {
            .init(state: .installed, version: "27.0.0.0.1.1000000000", path: "/Library/Developer/CommandLineTools")
        }
    )
}

/// Finds both sample apps and one definition file.
private struct AgentRequestApps: PendingAppRunningStateObserving, AppAutoPatchProgressObserving,
    InstalledAppSignatureReading, DefinitionFileReading {
    func observeRunningState(bundleIdentifier _: String, sampledAt: UInt64) -> PendingAppEvidenceV1 {
        PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
    }

    func observeProgress(target _: PatcherProgressScopeTarget, sampledAt: UInt64) -> PatcherProgressEvidenceV1 {
        PatcherProgressEvidenceV1(result: .observed, observedAt: sampledAt - 2, stage: .detected)
    }

    func installedSignatures(bundleIdentifiers: Set<String>) -> [String: InstalledSignatureV2] {
        Dictionary(uniqueKeysWithValues: bundleIdentifiers.map {
            ($0, InstalledSignatureV2(result: .signed, teamIdentifier: "ABCDE12345"))
        })
    }

    func observationPass() -> any PendingAppRunningStateObserving { self }
    func observationPass() -> any AppAutoPatchProgressObserving { self }

    func read(paths: [String], maximumBytes _: UInt64) -> [ObservedDefinitionFile]? {
        paths.map { ObservedDefinitionFile(path: $0, size: 42, sha256: String(repeating: "a", count: 64)) }
    }
}

/// One formula, one cask and one formula in the catalogue, as Homebrew prints them.
private struct AgentRequestInventory: HomebrewCommandRunning, HomebrewDependencyCommandRunning, HomebrewInventoryClock {
    func now() async -> Date { Date(timeIntervalSince1970: 1_786_485_600) }

    func dependencies(for _: String, observation _: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        HomebrewCommandOutput(stdout: Data("openssl@3\n".utf8))
    }

    func dependencies(
        forEach formulae: [String], observation _: HomebrewDependencyObservation
    ) async throws -> HomebrewCommandOutput {
        HomebrewCommandOutput(stdout: Data(formulae.map { "\($0): openssl@3\n" }.joined().utf8))
    }

    func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput {
        let output = switch command {
        case .inventory:
            """
            {"formulae":[{"name":"ripgrep","tap":"homebrew/core","desc":"Search tool","homepage":"https://example.invalid/",\
            "installed":[{"version":"1.0.0","installed_on_request":true}],"linked_keg":"1.0.0","keg_only":false,\
            "pinned":false,"outdated":true,"license":"MIT"}],"casks":[{"token":"example","tap":"homebrew/cask",\
            "name":["Example"],"desc":"Example app","homepage":"https://example.invalid/","installed":"1.0",\
            "outdated":false,"auto_updates":true,"pinned":false,"pinned_version":null}]}
            """
        case .outdated:
            """
            {"formulae":[{"name":"ripgrep","installed_versions":["1.0.0"],"current_version":"1.1.0",\
            "pinned":false,"pinned_version":null}],"casks":[]}
            """
        case .formulaMetadata:
            """
            {"formulae":[{"name":"wget","full_name":"wget","tap":"homebrew/core","desc":null,"homepage":null,\
            "versions":{"stable":"1.2.3"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,\
            "outdated":false,"license":"GPL-3.0-or-later"}],"casks":[]}
            """
        case .version:
            "Homebrew 6.0.18\n"
        }
        return HomebrewCommandOutput(stdout: Data(output.utf8))
    }
}
