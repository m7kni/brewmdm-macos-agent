import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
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

private struct DeviceFactsSessionAcquirer: DeviceSessionAcquiring {
    func acquireSession() throws -> DeviceSessionCredential { try .init(bytes: Data(0 ..< 32)) }
}

private final class DeviceFactsRecordingTransport: AgentHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?

    var body: Data? { lock.withLock { stored } }

    func deviceFacts(body: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
        lock.withLock { stored = body }
        return AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: Data())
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
