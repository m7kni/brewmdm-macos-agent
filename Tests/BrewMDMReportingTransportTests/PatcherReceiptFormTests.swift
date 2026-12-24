import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("Patcher receipt forms")
struct PatcherReceiptFormTests {
    private static let page = Data("""
    {"protocolVersion":1,"nextAfter":null,"scopes":[{"scopeId":"10000000-0000-4000-8000-000000000001",
     "itemId":"20000000-0000-4000-8000-000000000001","kind":"patcher-progress",
     "bundleIdentifier":"example.invalid.PatchedApp","targetVersion":"2.3.0",
     "expectedPatcherRelease":"4.0.0-301","patcherLabel":"patched-app","issuedAt":1797140000}]}
    """.utf8)

    @Test("only a 400 makes the client send the same sample in the older form", arguments: [400, 409, 422, 503])
    func olderServerGetsTheOlderForm(_ status: Int) async throws {
        let transport = FixtureAppReportingTransport()
        await transport.setScopeResponses([AgentHTTPResponse(
            statusCode: 200, retryAfter: nil, body: Self.page, contentType: "application/json",
            contentEncoding: nil, cacheControl: "no-store"
        )])
        await transport.setPatcherResponses([
            AgentHTTPResponse(statusCode: status, retryAfter: nil, body: Data()),
            AgentHTTPResponse(
                statusCode: 204, retryAfter: nil, body: Data(), contentType: nil,
                contentEncoding: nil, cacheControl: "no-store"
            ),
        ])
        let signed = InstalledSignatureV2(result: .signed, teamIdentifier: "ABCDE12345")
        let client = AppObservationReportClient(
            currentGeneration: {
                AppReportingEnrolmentGeneration(
                    origin: "https://reporting-device.example.test", instanceID: "fixture-instance",
                    deviceID: "fixture-device", keyID: "fixture-key", deviceAuthorityVersion: 1,
                    expectedPolicyKeyEpoch: 1
                )
            },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [
                try DeviceSessionCredential(bytes: Data(repeating: 9, count: DeviceAuthenticationV2Limits.credentialBytes)),
            ]),
            transport: transport,
            patcherProgressObserver: DeferredPatcherObserver(),
            signatureReader: FixtureSignatureReader(signature: signed),
            now: { 1_797_140_120 }
        )

        let summary = try await client.reportOnce()
        let posts = await transport.patcherPosts()
        let newer = try AppObservationReceiptsProtocolV1.decodePatcherProgressReceiptV2(try #require(posts.first))
        #expect(newer.installedSignature == signed)
        guard status == 400 else {
            #expect(posts.count == 1)
            #expect(summary.receiptsSubmitted == 0)
            return
        }
        try #require(posts.count == 2)
        #expect(summary == AppObservationReportPassSummary(
            disposition: .completed, scopesFetched: 1, receiptsSubmitted: 1
        ))
        #expect(try AppObservationReceiptsProtocolV1.decodePatcherProgressReceipt(posts[1]) == PatcherProgressReceiptV1(
            schemaId: patcherProgressReceiptSchemaIdV1, protocolVersion: 1, scopeId: newer.scopeId,
            bundleIdentifier: newer.bundleIdentifier, expectedPatcherRelease: newer.expectedPatcherRelease,
            sampledAt: newer.sampledAt, evidence: newer.evidence
        ))
    }
}

private struct DeferredPatcherObserver: AppAutoPatchProgressObserving {
    func observeProgress(target _: PatcherProgressScopeTarget, sampledAt: UInt64) -> PatcherProgressEvidenceV1 {
        PatcherProgressEvidenceV1(result: .observed, observedAt: sampledAt - 30, stage: .deferred)
    }
}

struct FixtureSignatureReader: InstalledAppSignatureReading {
    /// Nil leaves every app out of the answer.
    let signature: InstalledSignatureV2?

    func installedSignatures(bundleIdentifiers: Set<String>) -> [String: InstalledSignatureV2] {
        guard let signature else { return [:] }
        return Dictionary(uniqueKeysWithValues: bundleIdentifiers.map { ($0, signature) })
    }
}
