import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Test("device facts reporting emits required nil members as null through the shipping path")
func deviceFactsReportingEmitsRequiredNilMembersAsNull() async throws {
    let facts = try DeviceFactsProtocolV1.decode(Data("""
    {
      "hashRevision":"brewmdm.device-facts/v1",
      "collectedAt":"2026-09-06T09:20:00Z",
      "operatingSystem":{"name":"macOS","version":"26.0","build":"25A100"},
      "hardware":{
        "modelIdentifier":null,"marketingName":null,
        "architecture":"arm64","chip":null,
        "physicalMemoryBytes":null,"storageCapacityBytes":null,
        "storageFreeBytes":null,"serialNumber":null
      },
      "runtime":{"uptimeSeconds":null,"lastBootAt":null,"locale":null,"timeZone":null},
      "security":{
        "systemIntegrityProtectionEnabled":null,"fileVaultEnabled":null,
        "gatekeeperEnabled":null,"firewallEnabled":null,"secureBoot":null,
        "xprotectVersion":null
      },
      "configurationProfiles":[{"identifier":"com.example.device","uuid":"f69f0000-0000-4000-8000-000000000001","displayName":null,"organization":null,"installedAt":null,"scope":"device"}]
    }
    """.utf8))
    let transport = DeviceFactsRecordingTransport()
    let client = DeviceFactsReportClient(
        collect: { facts },
        sessionAcquirer: DeviceFactsSessionAcquirer(),
        transport: transport
    )

    try await client.report()

    let body = try #require(transport.body)
    if let artifactPath = ProcessInfo.processInfo.environment["BREWMDM_DEVICE_FACTS_ARTIFACT"] {
        try body.write(to: URL(fileURLWithPath: artifactPath), options: [.atomic])
    }

    #expect(try DeviceFactsProtocolV1.decode(body) == facts)
    let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    let hardware = try #require(root["hardware"] as? [String: Any])
    for key in [
        "modelIdentifier",
        "marketingName",
        "chip",
        "physicalMemoryBytes",
        "storageCapacityBytes",
        "storageFreeBytes",
        "serialNumber",
    ] {
        #expect(hardware[key] is NSNull, "hardware.\(key)")
    }
    let runtime = try #require(root["runtime"] as? [String: Any])
    for key in ["uptimeSeconds", "lastBootAt", "locale", "timeZone"] {
        #expect(runtime[key] is NSNull, "runtime.\(key)")
    }
    let security = try #require(root["security"] as? [String: Any])
    for key in [
        "systemIntegrityProtectionEnabled",
        "fileVaultEnabled",
        "gatekeeperEnabled",
        "firewallEnabled",
        "secureBoot",
        "xprotectVersion",
    ] {
        #expect(security[key] is NSNull, "security.\(key)")
    }
    #expect(security["daemonPrivacyGrants"] == nil)
    let profile = try #require((root["configurationProfiles"] as? [[String: Any]])?.first)
    #expect(profile["displayName"] is NSNull)
    #expect(profile["organization"] is NSNull)
    #expect(profile["installedAt"] is NSNull)
}

private enum MacToolsSample: String, CaseIterable, Sendable {
    case installed
    case installedWithoutReceipt
    case missing
    case incomplete
    case undetermined

    var observation: CommandLineToolsProbe.Observation {
        switch self {
        case .installed:
            .init(state: .installed, version: "27.0.0.0.1.1000000000", path: "/fixture-tools")
        case .installedWithoutReceipt:
            .init(state: .installed, version: nil, path: "/fixture-tools")
        case .missing:
            .init(state: .notInstalled, version: nil, path: nil)
        case .incomplete:
            .init(state: .incomplete, version: nil, path: nil)
        case .undetermined:
            .init(state: .undetermined, version: nil, path: nil)
        }
    }

    var expectedTools: String {
        switch self {
        case .installed:
            #"{"state":"installed","version":"27.0.0.0.1.1000000000","path":"/Library/Developer/CommandLineTools"}"#
        case .installedWithoutReceipt:
            #"{"state":"installed","version":null,"path":"/Library/Developer/CommandLineTools"}"#
        case .missing:
            #"{"state":"not-installed","version":null,"path":null}"#
        case .incomplete:
            #"{"state":"incomplete","version":null,"path":null}"#
        case .undetermined:
            #"{"state":"undetermined","version":null,"path":null}"#
        }
    }
}

@Test("the Mac reporter sends closed V4 facts and reuses their original bytes after a 401", arguments: MacToolsSample.allCases)
private func macDeviceFactsV4ReportsToolsWithoutRewritingRetry(sample: MacToolsSample) async throws {
    let transport = DeviceFactsRecordingTransport(statuses: [401, 200])
    let session = RefreshingFactsSession()
    let client = DeviceFactsReportClient(
        macOSCollector: fixtureMacCollector(sample), sessionAcquirer: session, transport: transport
    )

    try await client.report()

    let body = try #require(transport.bodies.first)
    #expect(transport.bodies == [body, body])
    #expect(await session.invalidations == 1)
    let v4 = try DeviceFactsProtocolV4.decode(body)
    #expect(v4.platform == .macos)
    #expect(v4.collectedAt == "2030-01-02T12:00:00Z")
    #expect(v4.homebrewPrefixObservations == nil)
    let expected = Data("""
    {
      "hashRevision":"brewmdm.device-facts/v4","platform":"macos","collectedAt":"2030-01-02T12:00:00Z",
      "operatingSystem":{"name":"macOS","version":"27.0.0","build":"26A100"},
      "hardware":{"modelIdentifier":"VirtualMac2,1","marketingName":null,"architecture":"arm64","chip":null,
        "physicalMemoryBytes":null,"storageCapacityBytes":null,"storageFreeBytes":null,"serialNumber":null},
      "runtime":{"uptimeSeconds":null,"lastBootAt":null,"locale":null,"timeZone":null},
      "security":{"systemIntegrityProtectionEnabled":true,"fileVaultEnabled":null,"gatekeeperEnabled":null,
        "firewallEnabled":null,"secureBoot":null,"xprotectVersion":null,
        "daemonPrivacyGrants":{"fullDiskAccess":"denied","appManagement":"undetermined"}},
      "configurationProfiles":[],"commandLineTools":\(sample.expectedTools)
    }
    """.utf8)
    #expect(try canonicalFactsBytes(body) == canonicalFactsBytes(expected))
    #expect(throws: DeviceInventoryProtocolError.self) { try DeviceFactsProtocolV3.decode(body) }
}

@Test("a report retried after a 401 collects once")
private func deviceFactsRetryDoesNotCollectAgain() async throws {
    let probes = ProbeCounter()
    let transport = DeviceFactsRecordingTransport(statuses: [401, 200])
    try await DeviceFactsReportClient(
        macOSCollector: countingMacCollector(probes), sessionAcquirer: RefreshingFactsSession(), transport: transport
    ).report()

    #expect(transport.bodies.count == 2)
    // One collection runs each of the nine counted probes once.
    #expect(probes.count == 9)
}

@Test("a schema refusal does not downgrade a Mac V4 report or refresh its session")
private func macDeviceFactsV4SchemaRefusalDoesNotDowngrade() async throws {
    let transport = DeviceFactsRecordingTransport(statuses: [400])
    let session = RefreshingFactsSession()
    let client = DeviceFactsReportClient(
        macOSCollector: fixtureMacCollector(.undetermined), sessionAcquirer: session, transport: transport
    )

    await #expect(throws: DeviceFactsReportError.terminal) { try await client.report() }

    let body = try #require(transport.bodies.first)
    #expect(transport.bodies == [body])
    #expect(await session.invalidations == 0)
    #expect(try DeviceFactsProtocolV4.decode(body).commandLineTools.state == .undetermined)
}

@Test("a gateway failure leaves device facts for the next report", arguments: [502, 504])
private func gatewayFailureLeavesDeviceFactsUnavailable(_ status: Int) async throws {
    let transport = DeviceFactsRecordingTransport(statuses: [status])
    let client = DeviceFactsReportClient(
        macOSCollector: fixtureMacCollector(.undetermined),
        sessionAcquirer: DeviceFactsSessionAcquirer(),
        transport: transport
    )

    await #expect(throws: DeviceFactsReportError.unavailable) { try await client.report() }
    #expect(transport.bodies.count == 1)
}

@Test("one report runs each command-backed probe once, and a report with no session runs none")
private func deviceFactsProbesWaitForASession() async throws {
    let reported = ProbeCounter()
    try await DeviceFactsReportClient(
        macOSCollector: countingMacCollector(reported),
        sessionAcquirer: DeviceFactsSessionAcquirer(),
        transport: DeviceFactsRecordingTransport()
    ).report()
    #expect(reported.count == 9)

    let refused = ProbeCounter()
    let transport = DeviceFactsRecordingTransport()
    let client = DeviceFactsReportClient(
        macOSCollector: countingMacCollector(refused), sessionAcquirer: UnavailableFactsSession(), transport: transport
    )
    await #expect(throws: DeviceFactsReportError.unavailable) { try await client.report() }
    #expect(refused.count == 0)
    #expect(transport.bodies.isEmpty)
}

@Test("more device facts collections than cores leave the cooperative pool answering")
private func deviceFactsProbesLeaveTheCooperativePoolFree() async {
    let runs = ProcessInfo.processInfo.activeProcessorCount + 2
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    // Each collection waits in its first command probe, as on a command that has not finished.
    let collector = countingMacCollector(ProbeCounter()) {
        entered.signal()
        _ = release.wait(timeout: .now() + 30)
        throw MacOSDeviceFactsCollectorError.unavailable
    }
    let client = DeviceFactsReportClient(
        macOSCollector: collector, sessionAcquirer: DeviceFactsSessionAcquirer(), transport: DeviceFactsRecordingTransport()
    )
    let reports = (0 ..< runs).map { _ in Task.detached(priority: .medium) { _ = try? await client.report() } }

    // Its own thread watches. A dispatch queue would not do: blocked pool threads can hold back its work too,
    // and the watch would then begin only once the waits are over.
    let answered: Bool = await withCheckedContinuation { continuation in
        Thread.detachNewThread {
            let limit = DispatchTime.now() + 3
            for _ in 0 ..< runs where entered.wait(timeout: limit) == .timedOut { break }
            let answer = DispatchSemaphore(value: 0)
            Task.detached(priority: .medium) { answer.signal() }
            let answered = answer.wait(timeout: .now() + 10) == .success
            for _ in 0 ..< runs { release.signal() }
            continuation.resume(returning: answered)
        }
    }
    for report in reports { await report.value }

    #expect(answered)
}

/// Counts the probes that run a command on a real Mac.
private final class ProbeCounter: Sendable {
    private let calls = Mutex(0)
    var count: Int { calls.withLock { $0 } }
    func answer<Value>(_ value: Value) -> Value {
        calls.withLock { $0 += 1 }
        return value
    }
}

private func countingMacCollector(
    _ probes: ProbeCounter, beforeOperatingSystem: @escaping @Sendable () throws -> Void = {}
) -> MacOSDeviceFactsCollector {
    MacOSDeviceFactsCollector(probe: DeviceFactsHostProbe(
        now: { Date(timeIntervalSince1970: 1_893_585_600) },
        operatingSystem: {
            try beforeOperatingSystem()
            return probes.answer(("27.0.0", "26A100"))
        },
        modelIdentifier: { "VirtualMac2,1" }, marketingName: { probes.answer(nil) }, architecture: { .arm64 },
        chip: { probes.answer(nil) },
        physicalMemoryBytes: { nil }, storage: { (nil, nil) }, uptimeSeconds: { nil },
        locale: { nil }, timeZone: { nil }, serialNumber: { nil },
        systemIntegrityProtectionEnabled: { probes.answer(nil) }, fileVaultEnabled: { probes.answer(nil) },
        gatekeeperEnabled: { probes.answer(nil) }, firewallEnabled: { probes.answer(nil) },
        secureBoot: { probes.answer(nil) }, xprotectVersion: { nil },
        daemonPrivacyGrants: {
            try JSONDecoder().decode(
                DaemonPrivacyGrantsPayload.self,
                from: Data(#"{"fullDiskAccess":"denied","appManagement":"undetermined"}"#.utf8)
            )
        },
        configurationProfiles: { [] },
        commandLineTools: { probes.answer(.init(state: .undetermined, version: nil, path: nil)) }
    ))
}

private struct UnavailableFactsSession: DeviceSessionAcquiring {
    func acquireSession() throws -> DeviceSessionCredential { throw DeviceSessionAcquisitionError.retryable(retryAfter: nil) }
}

private func canonicalFactsBytes(_ raw: Data) throws -> Data {
    try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: raw), options: [.sortedKeys, .withoutEscapingSlashes])
}

private func fixtureMacCollector(_ sample: MacToolsSample) -> MacOSDeviceFactsCollector {
    MacOSDeviceFactsCollector(probe: DeviceFactsHostProbe(
        now: { Date(timeIntervalSince1970: 1_893_585_600) },
        operatingSystem: { ("27.0.0", "26A100") },
        modelIdentifier: { "VirtualMac2,1" }, marketingName: { nil }, architecture: { .arm64 }, chip: { nil },
        physicalMemoryBytes: { nil }, storage: { (nil, nil) }, uptimeSeconds: { nil },
        locale: { nil }, timeZone: { nil }, serialNumber: { nil },
        systemIntegrityProtectionEnabled: { true }, fileVaultEnabled: { nil }, gatekeeperEnabled: { nil },
        firewallEnabled: { nil }, secureBoot: { nil }, xprotectVersion: { nil },
        daemonPrivacyGrants: {
            try JSONDecoder().decode(
                DaemonPrivacyGrantsPayload.self,
                from: Data(#"{"fullDiskAccess":"denied","appManagement":"undetermined"}"#.utf8)
            )
        },
        configurationProfiles: { [] }, commandLineTools: { sample.observation }
    ))
}

private actor RefreshingFactsSession: DeviceSessionAcquiring {
    private(set) var invalidations = 0

    func acquireSession() throws -> DeviceSessionCredential {
        try .init(bytes: Data(repeating: UInt8(invalidations + 1), count: 32))
    }

    func invalidateSession(rejectedCredential _: DeviceSessionCredential) async { invalidations += 1 }
}

private struct DeviceFactsSessionAcquirer: DeviceSessionAcquiring {
    func acquireSession() throws -> DeviceSessionCredential { try .init(bytes: Data(0 ..< 32)) }
}

private final class DeviceFactsRecordingTransport: AgentHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let statuses: [Int]
    private var stored: [Data] = []

    init(statuses: [Int] = [200]) { self.statuses = statuses }
    var body: Data? { lock.withLock { stored.last } }
    var bodies: [Data] { lock.withLock { stored } }

    func deviceFacts(body: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
        try lock.withLock {
            let index = stored.count
            stored.append(body)
            guard statuses.indices.contains(index) else { throw AgentHTTPTransportError.invalidRequest }
            return AgentHTTPResponse(statusCode: statuses[index], retryAfter: nil, body: Data())
        }
    }

    func challenge(body _: Data) async throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
    func session(body _: Data, idempotencyKey _: String) async throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
    func inventory(body _: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
    func containment(body _: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
    func catalogueSelfInstall(body _: Data, idempotencyKey _: String, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }
    func catalogue(body _: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
    func catalogueRequest(body _: Data, idempotencyKey _: String, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse { throw AgentHTTPTransportError.invalidRequest }
}
