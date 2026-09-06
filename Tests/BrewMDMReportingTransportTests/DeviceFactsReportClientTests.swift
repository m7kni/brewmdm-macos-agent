import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Test("device facts reporting preserves null profile metadata required by the pinned protocol")
func deviceFactsReportingPreservesNullProfileMetadata() async throws {
    let facts = try DeviceFactsProtocolV1.decode(Data("""
    {
      "hashRevision":"brewmdm.device-facts/v1",
      "collectedAt":"2026-09-06T09:20:00Z",
      "operatingSystem":{"name":"macOS","version":"26.0","build":"25A100"},
      "hardware":{
        "modelIdentifier":"Mac16,1","marketingName":"MacBook Pro",
        "architecture":"arm64","chip":"Apple M4",
        "physicalMemoryBytes":18000000000,"storageCapacityBytes":1000000000000,
        "storageFreeBytes":500000000000,"serialNumber":"SERIAL123"
      },
      "runtime":{"uptimeSeconds":3600,"lastBootAt":"2026-09-06T08:20:00Z","locale":"en_GB","timeZone":"Europe/London"},
      "security":{
        "systemIntegrityProtectionEnabled":true,"fileVaultEnabled":true,
        "gatekeeperEnabled":true,"firewallEnabled":true,"secureBoot":"full",
        "xprotectVersion":"5294",
        "daemonPrivacyGrants":{"fullDiskAccess":"undetermined","appManagement":"undetermined"}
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
    #expect(try DeviceFactsProtocolV1.decode(body) == facts)
    let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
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
