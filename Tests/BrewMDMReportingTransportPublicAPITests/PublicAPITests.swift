import BrewMDMDeviceIdentity
import BrewMDMReportingTransport
import Foundation
import Testing

@Suite("reporting transport public API")
struct PublicAPITests {
    @Test("custom attribute reporter references infer without argument labels or type annotations")
    func inferredCustomAttributeReporterReferences() {
        let collect = CustomAttributeDataOnlyValues.collect
        let makeReporter = CustomAttributeReportClient.init
        _ = (collect, makeReporter)
    }

    @Test("the library product is consumable without testable import")
    func publicSurface() throws {
        let transport = PublicTransport()
        let sessions = PublicSession()
        let retryPolicy = ReportingRetryPolicy(
            now: { Date(timeIntervalSince1970: 1_785_744_000) },
            random: { 0 }
        )

        _ = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: "https://brewmdm.uk"))
        )
        _ = HomebrewInventoryReportClient(
            collect: { fatalError("compile-only capability") },
            sessionAcquirer: sessions,
            transport: transport,
            retryPolicy: retryPolicy,
            sleep: { _ in }
        )
        _ = DeviceSessionClient(
            instanceId: "123e4567-e89b-42d3-a456-426614174000",
            deviceId: "123e4567-e89b-42d3-a456-426614174001",
            keyId: "123e4567-e89b-42d3-a456-426614174002",
            proofBuilder: DeviceIdentityProofBuilder(signingKey: PublicSigningKey()),
            transport: transport,
            idempotencyKey: { "public-api-idempotency" }
        )
        _ = AgentHTTPResponse(statusCode: 503, retryAfter: "1", body: Data())
        _ = AgentHTTPTransportError.transportFailed
        _ = DeviceSessionAcquisitionError.retryable(
            retryAfter: DeviceSessionRetryAfter(delaySeconds: 1)
        )
        _ = HomebrewInventoryReportError.unavailable
    }
}

private actor PublicSession: DeviceSessionAcquiring {
    func acquireSession() throws -> DeviceSessionCredential {
        try DeviceSessionCredential(bytes: Data(repeating: 0, count: 32))
    }
}

private actor PublicTransport: AgentHTTPTransport {
    func challenge(body: Data) throws -> AgentHTTPResponse {
        AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
    }

    func session(body: Data, idempotencyKey: String) throws -> AgentHTTPResponse {
        AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
    }

    func inventory(
        body: Data,
        credential: DeviceSessionCredential
    ) throws -> AgentHTTPResponse {
        AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
    }
}

private struct PublicSigningKey: DeviceIdentitySigningKey {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper

    func publicKeyX963() async throws -> Data { Data(repeating: 0, count: 65) }
    func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        Data(repeating: 0, count: 64)
    }
}
