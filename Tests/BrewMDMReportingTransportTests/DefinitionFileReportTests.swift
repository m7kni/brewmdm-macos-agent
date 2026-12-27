import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import CryptoKit
import Darwin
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
        root: String = "/Library/Application Support/AppAutoPatch/Installomator/",
        paths: [String] = ["Installomator.sh"],
        issuedAt: UInt64 = definitionIssuedAt
    ) -> Data {
        let encodedPaths = paths.map { "\"\($0)\"" }.joined(separator: ",")
        return Data("""
        {"schemaId":"urn:brewmdm:protocol:definition-file-scope-page:v1","protocolVersion":1,"scopes":[\
        {"scopeId":"\(definitionScopeID)","itemId":"\(definitionItemID)","attemptId":"\(definitionAttemptID)",\
        "kind":"definition-files","root":"\(root)","paths":[\(encodedPaths)],"issuedAt":\(issuedAt)}],"nextAfter":null}
        """.utf8)
    }

    private func definitionClient(
        read: @escaping @Sendable ([String]) -> [ObservedDefinitionFile]?
    ) throws -> AppObservationReportClient {
        try definitionClient(reader: FixtureDefinitionFileReader(handler: read))
    }

    private func definitionClient(reader: any DefinitionFileReading) throws -> AppObservationReportClient {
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
            definitionFileReader: reader,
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

    @Test("legacy Audacity and all eight reviewed paths are read from disk and reported")
    func definitionScopePostsAllReviewedFiles() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let resolvedRoot = try #require(realpath(root.path, nil))
        defer { free(resolvedRoot) }
        let reader = DarwinDefinitionFileReader(rootDirectory: String(cString: resolvedRoot) + "/")
        let paths = [
            "Installomator.sh",
            "LabelVersionHelper.zsh",
            "fragments/functions.sh",
            "fragments/labels/audacity3.sh",
            "fragments/labels/firefoxpkg.sh",
            "fragments/labels/googlechromepkg.sh",
            "fragments/labels/microsoftedge.sh",
            "fragments/labels/nextcloud.sh",
        ]
        let expected = try paths.enumerated().map { index, path in
            let file = root.appendingPathComponent(path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = Data(repeating: 0xa5, count: index + 1)
            try bytes.write(to: file)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return DefinitionFileV1(path: path, size: UInt64(bytes.count), sha256: digest)
        }

        defer { AppReportingStubURLProtocol.reset() }
        for files in [Array(expected.prefix(4)), expected] {
            AppReportingStubURLProtocol.reset()
            let page = Self.definitionScopePage(paths: files.map(\.path))
            AppReportingStubURLProtocol.enqueue([
                .json(path: Self.definitionScopePath, query: nil, body: page),
                .noContent(path: Self.definitionReceiptPath),
            ])
            let client = try definitionClient(reader: reader)

            let summary = try await client.reportDefinitionFilesOnce()
            #expect(summary.disposition == .completed)
            try #require(summary.receiptsSubmitted == 1, "A scope containing only reviewed paths must post one receipt")
            let requests = AppReportingStubURLProtocol.capturedRequests()
            #expect(requests.map(\.path) == [Self.definitionScopePath, Self.definitionReceiptPath])
            let request = try #require(requests.last)
            let receipt = try DefinitionFilesProtocolV1.decodeReceipt(request.body)
            #expect(receipt.files == files)
        }
    }

    @Test("a mixed scope is refused without reading or posting any of its files")
    func definitionScopeRejectsMixedPaths() async throws {
        AppReportingStubURLProtocol.reset()
        defer { AppReportingStubURLProtocol.reset() }
        let page = Self.definitionScopePage(paths: [
            "Installomator.sh", "fragments/labels/firefoxpkg.sh", "fragments/labels/other.sh",
        ])
        AppReportingStubURLProtocol.enqueue([
            .json(path: Self.definitionScopePath, query: nil, body: page),
            .noContent(path: Self.definitionReceiptPath),
        ])
        let client = try definitionClient { _ in
            Issue.record("A mixed scope must not reach the reader")
            return []
        }

        let summary = try await client.reportDefinitionFilesOnce()
        #expect(summary.scopesRefused == 1)
        #expect(summary.receiptsSubmitted == 0)
        #expect(AppReportingStubURLProtocol.capturedRequests().map(\.path) == [Self.definitionScopePath])
    }

    @Test("an unsafe relative path invalidates the scope response")
    func definitionScopeRejectsUnsafePath() async throws {
        AppReportingStubURLProtocol.reset()
        defer { AppReportingStubURLProtocol.reset() }
        let page = Self.definitionScopePage(paths: ["Installomator.sh", "fragments/../Installomator.sh"])
        AppReportingStubURLProtocol.enqueue([.json(path: Self.definitionScopePath, query: nil, body: page)])
        let client = try definitionClient { _ in
            Issue.record("An unsafe scope must not reach the reader")
            return []
        }

        await #expect(throws: AppObservationReportError.invalidScopeResponse) {
            try await client.reportDefinitionFilesOnce()
        }
        #expect(AppReportingStubURLProtocol.capturedRequests().map(\.path) == [Self.definitionScopePath])
    }

    @Test("a failed reading, a location off the fixed list or a scope from this second sends nothing")
    func definitionScopeSendsNothingWithoutAReading() async throws {
        defer { AppReportingStubURLProtocol.reset() }
        let pages = [
            Self.definitionScopePage(),
            Self.definitionScopePage(root: "/private/etc/"),
            Self.definitionScopePage(paths: ["fragments/labels/other.sh"]),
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
