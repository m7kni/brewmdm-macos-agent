import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMReportingTransport

/// Part of the serialised app observation suite, because both drive the same URL stub.
extension AppObservationReportClientTests {
    private static let definitionScopePath = "/agent/v1/app-reporting/definition-files/scope"
    private static let definitionReceiptPath = "/agent/v1/app-reporting/definition-files"
    private static let definitionScopeID = "10000000-0000-4000-8000-000000000001"
    private static let definitionItemID = "20000000-0000-4000-8000-000000000001"
    private static let definitionAttemptID = "30000000-0000-4000-8000-000000000001"
    private static let definitionIssuedAt: UInt64 = 1_797_140_000
    private static let definitionReadAt: UInt64 = 1_797_140_120

    private static func definitionScopePage(
        root: String = DefinitionFileLocations.root,
        path: String = "Installomator.sh",
        issuedAt: UInt64 = definitionIssuedAt
    ) -> Data {
        Data("""
        {"schemaId":"urn:brewmdm:protocol:definition-file-scope-page:v1","protocolVersion":1,"scopes":[\
        {"scopeId":"\(definitionScopeID)","itemId":"\(definitionItemID)","attemptId":"\(definitionAttemptID)",\
        "kind":"definition-files","root":"\(root)","paths":["\(path)"],"issuedAt":\(issuedAt)}],"nextAfter":null}
        """.utf8)
    }

    private func definitionClient(
        read: @escaping @Sendable ([String]) -> [ObservedDefinitionFile]?
    ) throws -> AppObservationReportClient {
        let transport = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: "https://reporting-device.example.test")),
            protocolClasses: [AppReportingStubURLProtocol.self]
        )
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 7, count: 32))
        return AppObservationReportClient(
            currentGeneration: {
                AppReportingEnrolmentGeneration(
                    origin: "https://reporting-device.example.test",
                    instanceID: "30000000-0000-4000-8000-000000000001",
                    deviceID: "40000000-0000-4000-8000-000000000001",
                    keyID: "50000000-0000-4000-8000-000000000001",
                    deviceAuthorityVersion: 1,
                    expectedPolicyKeyEpoch: 1
                )
            },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [credential]),
            transport: transport,
            definitionFileReader: FixtureDefinitionFileReader(handler: read),
            now: { Self.definitionReadAt }
        )
    }

    @Test("a reviewed definition scope posts the size and digest of the files found")
    func definitionScopePostsReading() async throws {
        AppReportingStubURLProtocol.reset()
        defer { AppReportingStubURLProtocol.reset() }
        AppReportingStubURLProtocol.enqueue([
            .json(path: Self.definitionScopePath, query: nil, body: Self.definitionScopePage()),
            .noContent(path: Self.definitionReceiptPath),
        ])
        let digest = String(repeating: "a", count: 64)
        let client = try definitionClient { paths in
            paths.map { ObservedDefinitionFile(path: $0, size: 3, sha256: digest) }
        }

        let summary = try await client.reportDefinitionFilesOnce()
        #expect(summary.disposition == .completed)
        #expect(summary.receiptsSubmitted == 1)
        let requests = AppReportingStubURLProtocol.capturedRequests()
        try #require(requests.count == 2)
        let expected = """
        {"attemptId":"\(Self.definitionAttemptID)",\
        "files":[{"path":"Installomator.sh","sha256":"\(digest)","size":3}],\
        "observedAt":\(Self.definitionReadAt),"protocolVersion":1,\
        "schemaId":"urn:brewmdm:protocol:definition-file-receipt:v1","scopeId":"\(Self.definitionScopeID)"}
        """
        #expect(String(data: requests[1].body, encoding: .utf8) == expected)
    }

    @Test("a failed reading, a location off the fixed list or a scope from this second sends nothing")
    func definitionScopeSendsNothingWithoutAReading() async throws {
        defer { AppReportingStubURLProtocol.reset() }
        let pages = [
            Self.definitionScopePage(),
            Self.definitionScopePage(root: "/private/etc/"),
            Self.definitionScopePage(path: "fragments/labels/other.sh"),
            Self.definitionScopePage(issuedAt: Self.definitionReadAt),
        ]
        var summaries: [DefinitionFileReportSummary] = []
        for page in pages {
            AppReportingStubURLProtocol.reset()
            AppReportingStubURLProtocol.enqueue([.json(path: Self.definitionScopePath, query: nil, body: page)])
            let client = try definitionClient { _ in nil }
            summaries.append(try await client.reportDefinitionFilesOnce())
            #expect(AppReportingStubURLProtocol.capturedRequests().count == 1)
        }
        #expect(summaries.map(\.readingsFailed) == [1, 0, 0, 0])
        #expect(summaries.map(\.scopesRefused) == [0, 1, 1, 0])
        #expect(summaries.map(\.scopesSkippedClockSkew) == [0, 0, 0, 1])
    }

    @Test("a server that cannot answer now ends the pass without an error")
    func definitionScopeUnavailable() async throws {
        defer { AppReportingStubURLProtocol.reset() }
        for status in [409, 429, 502, 503, 504] {
            AppReportingStubURLProtocol.reset()
            AppReportingStubURLProtocol.enqueue([
                .init(path: Self.definitionScopePath, query: nil, status: status, headers: [:], body: Data()),
            ])
            let client = try definitionClient { _ in [] }

            #expect(try await client.reportDefinitionFilesOnce().disposition == .unavailable)
        }
    }

    @Test("a server without the definition file route is left alone")
    func definitionRouteMissing() async throws {
        AppReportingStubURLProtocol.reset()
        defer { AppReportingStubURLProtocol.reset() }
        AppReportingStubURLProtocol.enqueue([
            .init(path: Self.definitionScopePath, query: nil, status: 404, headers: [:], body: Data()),
        ])
        let client = try definitionClient { _ in [] }

        #expect(try await client.reportDefinitionFilesOnce().disposition == .routeUnavailable)
        #expect(AppReportingStubURLProtocol.capturedRequests().count == 1)
    }
}

private struct FixtureDefinitionFileReader: DefinitionFileReading {
    let handler: @Sendable ([String]) -> [ObservedDefinitionFile]?

    func read(paths: [String], maximumBytes _: UInt64) -> [ObservedDefinitionFile]? {
        handler(paths)
    }
}
