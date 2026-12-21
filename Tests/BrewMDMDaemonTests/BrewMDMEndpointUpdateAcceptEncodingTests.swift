import BrewMDMDeviceIdentity
import BrewMDMEndpointUpdate
import Foundation
import Synchronization
import Testing
@testable import BrewMDMDaemon

/// The update client refuses any reply that carries a Content-Encoding, so every request it
/// sends must ask for an identity reply. macos-agent#667: a compressed reply failed the poll.
@Suite("Endpoint update transport asks for an identity reply", .serialized)
struct BrewMDMEndpointUpdateAcceptEncodingTests {
    @Test("resolve, package download and configuration requests all send Accept-Encoding identity")
    func everyUpdateRequestAsksForIdentity() async throws {
        UpdateAcceptEncodingStubProtocol.reset()
        defer { UpdateAcceptEncodingStubProtocol.reset() }
        let transport = try BrewMDMDaemonEndpointUpdateTransport(
            baseOrigin: #require(URL(string: "https://agent.invalid")),
            credential: DeviceSessionCredential(bytes: Data(0...31)),
            configureSession: { $0.protocolClasses = [UpdateAcceptEncodingStubProtocol.self] }
        )

        _ = try await EndpointUpdateDeliveryClient(transport: transport).resolve()
        _ = try await transport.get(path: "/agent/v1/endpoint-update/packages/40000000-0000-4000-8000-000000000001")
        _ = try await transport.diagnosticsConfiguration()
        _ = try? await transport.brewConfiguration()
        try? await transport.acknowledgeBrewConfiguration(revision: 1, digest: String(repeating: "0", count: 64))

        let captured = UpdateAcceptEncodingStubProtocol.captured()
        #expect(captured.map(\.path) == [
            "/agent/v1/endpoint-update/resolve",
            "/agent/v1/endpoint-update/packages/40000000-0000-4000-8000-000000000001",
            "/api/v1/agent/diagnostics-level",
            "/agent/v1/brew-configuration/effective",
            "/agent/v1/brew-configuration/acknowledgements",
        ])
        #expect(captured.map(\.acceptEncoding) == Array(repeating: "identity", count: captured.count))
    }
}

private final class UpdateAcceptEncodingStubProtocol: URLProtocol, @unchecked Sendable {
    struct Captured: Sendable {
        let path: String
        let acceptEncoding: String?
    }

    private static let state = Mutex<[Captured]>([])

    static func reset() { state.withLock { $0 = [] } }
    static func captured() -> [Captured] { state.withLock { $0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let record = Captured(
            path: request.url?.path ?? "",
            acceptEncoding: request.value(forHTTPHeaderField: "Accept-Encoding")
        )
        Self.state.withLock { $0.append(record) }
        let body = Data(#"{"assignment":null,"rollbackAssignment":null,"pollAfterSeconds":300}"#.utf8)
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
