import BrewMDMDeviceIdentity
import BrewMDMMacOSProcess
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMReportingTransport

@Suite(.serialized)
struct ScriptReplayBootstrapPortAdapterTests {
    @Test("a lost acknowledgement uses a fresh generation rather than replaying its fence")
    func lostAcknowledgement() async throws {
        let fixture = try ScriptReplayPortFixture()
        let retryAuthority = try ScriptReplayPortFixture.makeAuthority(generation: ScriptReplayPortFixture.nextGeneration)
        BootstrapRequestRecorder.prepare([
            fixture.reply(#""state":"pending","inspectionId":"\#(fixture.inspectionID)""#),
            nil, // The peer may have committed the acknowledgement before the reply was lost.
            fixture.reply(
                #""state":"eligible","publicationId":"\#(fixture.publicationID)","inspectionId":"\#(fixture.nextInspectionID)""#,
                generation: ScriptReplayPortFixture.nextGeneration
            ),
        ])
        defer { BootstrapRequestRecorder.prepare([]) }
        let pending = try await fixture.port.inspect(authority: fixture.authority, session: fixture.session)
        #expect(pending.authority == fixture.authority)
        guard case .pending(let fence) = pending.disposition else {
            Issue.record("Expected a pending inspection fence")
            return
        }
        let moved = ScriptReplayBootstrapAcknowledgement(authority: retryAuthority, publicationID: fixture.publicationID)
        await #expect(throws: AgentHTTPTransportError.invalidRequest) {
            try await fixture.port.acknowledge(fence, proposal: moved, session: fixture.session)
        }
        let differentSession = try ScriptReplayPortFixture.makeSession()
        await #expect(throws: AgentHTTPTransportError.invalidRequest) {
            try await fixture.port.acknowledge(fence, proposal: fixture.proposal, session: differentSession)
        }
        await #expect(throws: AgentHTTPTransportError.transportFailed) {
            try await fixture.port.acknowledge(fence, proposal: fixture.proposal, session: fixture.session)
        }
        await #expect(throws: AgentHTTPTransportError.invalidRequest) {
            try await fixture.port.acknowledge(fence, proposal: fixture.proposal, session: fixture.session)
        }

        let recovered = try await fixture.port.inspect(authority: retryAuthority, session: fixture.session)
        #expect(recovered.authority == retryAuthority)
        guard case .eligible(let publicationID, let recoveryFence) = recovered.disposition else {
            Issue.record("Expected the already-acknowledged publication")
            return
        }
        #expect(publicationID == fixture.publicationID)
        #expect(recoveryFence == nil)
        fixture.expectRequests([
            fixture.request(["operation": "inspect"]),
            fixture.acknowledgementRequest,
            fixture.request(["operation": "inspect"], generation: ScriptReplayPortFixture.nextGeneration),
        ])
    }

    @Test("a storage hold needs acknowledgement of the exact inspected publication", arguments: [false, true])
    func heldPublication(refused: Bool) async throws {
        let fixture = try ScriptReplayPortFixture()
        BootstrapRequestRecorder.prepare([
            fixture.reply(
                #""state":"eligible","publicationId":"\#(fixture.publicationID)","inspectionId":"\#(fixture.inspectionID)","reason":"storage-unavailable""#
            ),
            fixture.reply(refused
                ? #""state":"refused","reason":"history-invalid""#
                : #""state":"eligible","publicationId":"\#(fixture.publicationID)""#),
        ])
        defer { BootstrapRequestRecorder.prepare([]) }
        let inspection = try await fixture.port.inspect(authority: fixture.authority, session: fixture.session)
        guard case .eligible(let publicationID, let recoveryFence) = inspection.disposition else {
            Issue.record("Expected an eligible publication with a recovery fence")
            return
        }
        #expect(publicationID == fixture.publicationID)
        let fence = try #require(recoveryFence)
        let differentProposal = ScriptReplayBootstrapAcknowledgement(
            authority: fixture.authority, publicationID: fixture.nextInspectionID
        )
        await #expect(throws: AgentHTTPTransportError.invalidRequest) {
            try await fixture.port.acknowledge(fence, proposal: differentProposal, session: fixture.session)
        }
        if refused {
            await #expect(throws: ScriptReplayBootstrapError.refused) {
                try await fixture.port.acknowledge(fence, proposal: fixture.proposal, session: fixture.session)
            }
        } else {
            let acknowledged = try await fixture.port.acknowledge(fence, proposal: fixture.proposal, session: fixture.session)
            #expect(acknowledged == fixture.proposal)
        }
        fixture.expectRequests([fixture.request(["operation": "inspect"]), fixture.acknowledgementRequest])
    }

    @Test("terminal and unknown inspections stay non-actionable and local refusals use the closed reasons")
    func terminalDispositionsAndRefusals() async throws {
        let fixture = try ScriptReplayPortFixture()
        let refused = fixture.reply(#""state":"refused","reason":"history-invalid""#)
        let unknown = fixture.reply(#""state":"unknown""#)
        BootstrapRequestRecorder.prepare([
            refused, unknown, refused, refused,
            fixture.reply(#""state":"pending","reason":"storage-unavailable""#),
        ])
        defer { BootstrapRequestRecorder.prepare([]) }
        let terminal = try await fixture.port.inspect(authority: fixture.authority, session: fixture.session)
        let absent = try await fixture.port.inspect(authority: fixture.authority, session: fixture.session)
        guard case .refused = terminal.disposition, case .unknown = absent.disposition else {
            Issue.record("Expected the terminal and unknown dispositions without a fence")
            return
        }
        for reason in [ScriptReplayBootstrapStorage.Refusal.historyMissing, .historyInvalid, .storageUnavailable] {
            try await fixture.port.refuse(reason, authority: fixture.authority, session: fixture.session)
        }
        fixture.expectRequests([
            fixture.request(["operation": "inspect"]),
            fixture.request(["operation": "inspect"]),
            fixture.request(["operation": "refuse", "reason": "history-missing"]),
            fixture.request(["operation": "refuse", "reason": "history-invalid"]),
            fixture.request(["operation": "refuse", "reason": "storage-unavailable"]),
        ])
    }

    @Test("the configured origin and echoed generation cannot be substituted")
    func rejectsMismatchedAuthority() async throws {
        let fixture = try ScriptReplayPortFixture()
        let otherOrigin = ScriptReplayBootstrapAuthority(
            origin: "https://other.example.invalid", instanceID: fixture.authority.instanceID,
            deviceID: fixture.authority.deviceID, generation: fixture.authority.generation
        )
        BootstrapRequestRecorder.prepare([
            fixture.reply(
                #""state":"pending","inspectionId":"\#(fixture.inspectionID)""#,
                generation: ScriptReplayPortFixture.nextGeneration
            ),
        ])
        defer { BootstrapRequestRecorder.prepare([]) }
        await #expect(throws: AgentHTTPTransportError.invalidOrigin) {
            try await fixture.port.inspect(authority: otherOrigin, session: fixture.session)
        }
        await #expect(throws: AgentHTTPTransportError.invalidResponse) {
            try await fixture.port.inspect(authority: fixture.authority, session: fixture.session)
        }
        fixture.expectRequests([fixture.request(["operation": "inspect"])])
    }
}

private struct ScriptReplayPortFixture {
    static let origin = "https://script-readiness.example.invalid:8443"
    static let initialGeneration = "a1000000-0000-4000-8000-000000000003"
    static let nextGeneration = "b1000000-0000-4000-8000-000000000003"
    static let sessionBytes = Data(0...31)

    let authority: ScriptReplayBootstrapAuthority
    let session: DeviceSessionCredential
    let port: ScriptReplayBootstrapPortAdapter
    let inspectionID = "10000000-0000-4000-8000-000000000004"
    let nextInspectionID = "10000000-0000-4000-8000-000000000005"
    let publicationID = "10000000-0000-4000-8000-000000000006"

    init() throws {
        authority = try Self.makeAuthority(generation: Self.initialGeneration)
        session = try Self.makeSession()
        let transport = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: Self.origin)), protocolClasses: [BootstrapRequestRecorder.self]
        )
        port = ScriptReplayBootstrapPortAdapter(transport: transport)
    }

    static func makeSession() throws -> DeviceSessionCredential { try DeviceSessionCredential(bytes: sessionBytes) }

    static func makeAuthority(generation: String) throws -> ScriptReplayBootstrapAuthority {
        ScriptReplayBootstrapAuthority(
            origin: origin, instanceID: "10000000-0000-4000-8000-000000000001",
            deviceID: "10000000-0000-4000-8000-000000000002", generation: try #require(UUID(uuidString: generation))
        )
    }

    var proposal: ScriptReplayBootstrapAcknowledgement {
        .init(authority: authority, publicationID: publicationID)
    }

    var acknowledgementRequest: [String: [String: String]] {
        request(["operation": "acknowledge", "inspectionId": inspectionID, "publicationId": publicationID])
    }

    func reply(_ fields: String, generation: String = Self.initialGeneration) -> Data {
        Data("""
        {"scriptReadiness": {
          "instanceId":"\(authority.instanceID)","deviceId":"\(authority.deviceID)",
          "bindingGeneration":"\(generation)",\(fields)
        }}
        """.utf8)
    }

    func request(_ operation: [String: String], generation: String = Self.initialGeneration) -> [String: [String: String]] {
        ["scriptReadiness": [
            "instanceId": authority.instanceID, "deviceId": authority.deviceID, "bindingGeneration": generation,
        ].merging(operation) { _, operationValue in operationValue }]
    }

    func expectRequests(_ expected: [[String: [String: String]]]) {
        let recorded = BootstrapRequestRecorder.requests
        let allReadinessPosts = recorded.allSatisfy(\.isReadinessPost)
        #expect(allReadinessPosts)
        #expect(recorded.map(\.body) == expected.map { Optional($0) })
    }
}

/// Session-local HTTP interception. There is no peer, runner, custodian or disk state.
private final class BootstrapRequestRecorder: URLProtocol {
    struct RecordedRequest: Sendable {
        let isReadinessPost: Bool
        let body: [String: [String: String]]?
    }

    private struct State: Sendable {
        var replies: [Data?] = []
        var requests: [RecordedRequest] = []
    }

    private static let state = Mutex(State())

    static func prepare(_ replies: [Data?]) { state.withLock { $0 = State(replies: replies) } }

    static var requests: [RecordedRequest] { state.withLock { $0.requests } }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let envelope = try? JSONDecoder().decode([String: [String: String]].self, from: Self.readBody(request))
        let syntheticBearer = ScriptReplayPortFixture.sessionBytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
        let isReadinessPost = request.url?.absoluteString == ScriptReplayPortFixture.origin + "/agent/v1/scripts/results"
            && request.httpMethod == "POST"
            && request.value(forHTTPHeaderField: "Authorization") == "Bearer \(syntheticBearer)"
            && request.value(forHTTPHeaderField: "Content-Type") == "application/json"
            && request.value(forHTTPHeaderField: "Idempotency-Key") == nil
        let reply = Self.state.withLock { state -> Data? in
            state.requests.append(RecordedRequest(isReadinessPost: isReadinessPost, body: envelope))
            return state.replies.isEmpty ? nil : state.replies.removeFirst()
        }
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}
