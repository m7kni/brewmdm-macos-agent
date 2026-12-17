import BrewMDMDeviceIdentity
import Foundation
import Testing

@testable import BrewMDMReportingTransport

private struct TerminalReadinessReplyFixture {
  let fields: String
  let state: ScriptReadinessState
  let reason: ScriptReadinessRefusal?
}

// Shares the serial suite's URLProtocol recorder. None of these requests reaches a peer.
extension URLSessionAgentHTTPTransportTests {
  @Test("readiness uses the result URL and the closed inspect, acknowledge and refuse alternatives")
  func scriptReadinessWireRoundTrip() async throws {
    let fixture = try ScriptReadinessFixture()
    let inspect = fixture.request(["operation": "inspect"])
    let acknowledge = fixture.request([
      "operation": "acknowledge", "inspectionId": fixture.fence, "publicationId": fixture.publication,
    ])
    let refuse = fixture.request(["operation": "refuse", "reason": "storage-unavailable"])
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.pending))
    defer { AgentHTTPStubURLProtocol.reset() }

    let inspection = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
    #expect(inspection.disposition.state == .pending)
    #expect(inspection.disposition.publicationID == nil)
    try fixture.expectRequest(inspect)

    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.eligible))
    let acknowledgement = try await fixture.transport.acknowledgeScriptReadiness(
      binding: fixture.binding, inspection: inspection, publicationID: fixture.publication, credential: fixture.credential
    )
    #expect(acknowledgement.state == .eligible)
    #expect(acknowledgement.publicationID == fixture.publication)
    try fixture.expectRequest(acknowledge)

    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.reply(
      #""state":"eligible","publicationId":"\#(fixture.publication)","reason":"storage-unavailable""#
    )))
    let refusal = try await fixture.transport.refuseScriptReadiness(
      binding: fixture.binding, reason: .storageUnavailable, credential: fixture.credential
    )
    #expect(refusal.state == .eligible)
    #expect(refusal.publicationID == fixture.publication)
    #expect(refusal.reason == .storageUnavailable)
    try fixture.expectRequest(refuse)
  }

  @Test("a terminal readiness refusal cannot report a transient hold for a known row")
  func scriptReadinessPairsRefusalWithRequestedReason() async throws {
    let fixture = try ScriptReadinessFixture()
    let transientReplies = [
      fixture.reply(#""state":"pending","reason":"storage-unavailable""#),
      fixture.reply(#""state":"eligible","publicationId":"\#(fixture.publication)","reason":"storage-unavailable""#),
    ]
    defer { AgentHTTPStubURLProtocol.reset() }
    for requestedReason in [ScriptReadinessRefusal.historyMissing, .historyInvalid] {
      let request = fixture.request(["operation": "refuse", "reason": requestedReason.rawValue])
      for reply in transientReplies {
        AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(reply))
        await #expect(throws: AgentHTTPTransportError.invalidResponse) {
          _ = try await fixture.transport.refuseScriptReadiness(
            binding: fixture.binding, reason: requestedReason, credential: fixture.credential
          )
        }
        try fixture.expectRequest(request)
      }

      // An already-latched reason need not match this report. An absent row stays unknown.
      AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.reply(#""state":"refused","reason":"history-invalid""#)))
      let terminal = try await fixture.transport.refuseScriptReadiness(
        binding: fixture.binding, reason: requestedReason, credential: fixture.credential
      )
      #expect(terminal.state == .refused)
      #expect(terminal.reason == .historyInvalid)
      #expect(terminal.publicationID == nil)
      try fixture.expectRequest(request)

      AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.reply(#""state":"unknown""#)))
      let absent = try await fixture.transport.refuseScriptReadiness(
        binding: fixture.binding, reason: requestedReason, credential: fixture.credential
      )
      #expect(absent.state == .unknown)
      #expect(absent.reason == nil)
      #expect(absent.publicationID == nil)
      try fixture.expectRequest(request)
    }
  }

  @Test("an ambiguous readiness acknowledgement requires a fresh inspection")
  func scriptReadinessDoesNotReplayAcknowledgement() async throws {
    let fixture = try ScriptReadinessFixture()
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.pending))
    defer { AgentHTTPStubURLProtocol.reset() }
    let inspection = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)

    AgentHTTPStubURLProtocol.reset(defaultPlan: .failure(secret: "synthetic-transport-interruption"))
    await #expect(throws: AgentHTTPTransportError.transportFailed) {
      _ = try await fixture.transport.acknowledgeScriptReadiness(
        binding: fixture.binding, inspection: inspection, publicationID: fixture.publication, credential: fixture.credential
      )
    }
    await #expect(throws: AgentHTTPTransportError.invalidRequest) {
      _ = try await fixture.transport.acknowledgeScriptReadiness(
        binding: fixture.binding, inspection: inspection, publicationID: fixture.publication, credential: fixture.credential
      )
    }
    try fixture.expectRequest(fixture.request([
      "operation": "acknowledge", "inspectionId": fixture.fence, "publicationId": fixture.publication,
    ]))

    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.eligibleInspection))
    let reread = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
    #expect(reread.disposition.state == .eligible)
    #expect(reread.disposition.publicationID == fixture.publication)
    try fixture.expectRequest(fixture.request(["operation": "inspect"]))
  }

  @Test("an eligible inspection cannot acknowledge a different binding, session or publication")
  func scriptReadinessRejectsLocalMismatches() async throws {
    let fixture = try ScriptReadinessFixture()
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.eligibleInspection))
    defer { AgentHTTPStubURLProtocol.reset() }
    let inspection = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
    let foreign = try ScriptReadinessBinding(
      origin: fixture.binding.origin, instanceID: fixture.binding.instanceID, deviceID: fixture.binding.deviceID,
      generation: "10000000-0000-4000-8000-000000000006"
    )
    let otherSession = try DeviceSessionCredential(bytes: Data(repeating: 23, count: 32))
    for (binding, credential, publication) in [
      (foreign, fixture.credential, fixture.publication),
      (fixture.binding, otherSession, fixture.publication),
      (fixture.binding, fixture.credential, fixture.fence),
    ] {
      await #expect(throws: AgentHTTPTransportError.invalidRequest) {
        _ = try await fixture.transport.acknowledgeScriptReadiness(
          binding: binding, inspection: inspection, publicationID: publication, credential: credential
        )
      }
    }
    try fixture.expectRequest(fixture.request(["operation": "inspect"]))
  }

  @Test("an eligible acknowledgement must echo the exact local ledger publication")
  func scriptReadinessChecksAcknowledgedPublication() async throws {
    let fixture = try ScriptReadinessFixture()
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.pending))
    defer { AgentHTTPStubURLProtocol.reset() }
    let inspection = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.reply(
      #""state":"eligible","publicationId":"\#(fixture.fence)""#
    )))
    await #expect(throws: AgentHTTPTransportError.invalidResponse) {
      _ = try await fixture.transport.acknowledgeScriptReadiness(
        binding: fixture.binding, inspection: inspection, publicationID: fixture.publication, credential: fixture.credential
      )
    }
    try fixture.expectRequest(fixture.request([
      "operation": "acknowledge", "inspectionId": fixture.fence, "publicationId": fixture.publication,
    ]))
  }

  @Test("a fenced server refusal never looks like an acknowledged publication")
  func scriptReadinessReturnsTerminalAcknowledgementRefusal() async throws {
    let fixture = try ScriptReadinessFixture()
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.pending))
    defer { AgentHTTPStubURLProtocol.reset() }
    let inspection = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.reply(#""state":"refused","reason":"history-invalid""#)))
    let result = try await fixture.transport.acknowledgeScriptReadiness(
      binding: fixture.binding, inspection: inspection, publicationID: fixture.publication, credential: fixture.credential
    )
    #expect(result.state == .refused)
    #expect(result.reason == .historyInvalid)
    #expect(result.publicationID == nil)
    try fixture.expectRequest(fixture.request([
      "operation": "acknowledge", "inspectionId": fixture.fence, "publicationId": fixture.publication,
    ]))
  }

  @Test("readiness accepts only the checked identity and the closed committed response")
  func scriptReadinessRejectsNonmatchingReplies() async throws {
    let fixture = try ScriptReadinessFixture()
    let other = "10000000-0000-4000-8000-000000000006"
    defer { AgentHTTPStubURLProtocol.reset() }
    for body in [
      fixture.pending.replacingOccurrences(of: fixture.binding.instanceID, with: other),
      fixture.pending.replacingOccurrences(of: fixture.binding.deviceID, with: other),
      fixture.pending.replacingOccurrences(of: fixture.binding.generation, with: other),
      fixture.pending.replacingOccurrences(of: "inspectionId", with: #"inspection\u0049d"#),
      fixture.reply(#""state":"pending","state":"unknown""#),
      fixture.reply(#""state":"unknown""#).replacingOccurrences(of: "{ \"scriptReadiness\"", with: #"{"runId":"fixture","scriptReadiness""#),
      fixture.reply(#""state":"unknown","reason":null""#),
      fixture.reply(#""state":"pending","inspectionId":"\#(fixture.fence)","publicationId":"\#(fixture.publication)""#),
      fixture.reply(#""state":"eligible","inspectionId":"\#(fixture.fence)""#),
      fixture.reply(#""state":"pending""#),
      fixture.reply(#""state":"unknown""#) + " {}",
    ] {
      AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(body))
      await #expect(throws: AgentHTTPTransportError.invalidResponse) {
        _ = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
      }
      try fixture.expectRequest(fixture.request(["operation": "inspect"]))
    }
    let terminalReplies = [
      TerminalReadinessReplyFixture(fields: #""state":"unknown""#, state: .unknown, reason: nil),
      TerminalReadinessReplyFixture(
        fields: #""state":"refused","reason":"history-invalid""#, state: .refused, reason: .historyInvalid
      ),
    ]
    for reply in terminalReplies {
      AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.reply(reply.fields)))
      let inspection = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
      #expect(inspection.disposition.state == reply.state)
      #expect(inspection.disposition.reason == reply.reason)
      await #expect(throws: AgentHTTPTransportError.invalidRequest) {
        _ = try await fixture.transport.acknowledgeScriptReadiness(
          binding: fixture.binding, inspection: inspection, publicationID: fixture.publication, credential: fixture.credential
        )
      }
      try fixture.expectRequest(fixture.request(["operation": "inspect"]))
    }
  }

  @Test("readiness rejects a foreign origin, redirect, cacheable or oversized response")
  func scriptReadinessConstrainsHTTPExchange() async throws {
    let fixture = try ScriptReadinessFixture()
    let foreignOrigin = "https://other.example.invalid"
    let foreignBinding = try ScriptReadinessBinding(
      origin: foreignOrigin, instanceID: fixture.binding.instanceID, deviceID: fixture.binding.deviceID,
      generation: fixture.binding.generation
    )
    defer { AgentHTTPStubURLProtocol.reset() }
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.pending))
    await #expect(throws: AgentHTTPTransportError.invalidOrigin) {
      _ = try await fixture.transport.inspectScriptReadiness(binding: foreignBinding, credential: fixture.credential)
    }
    #expect(AgentHTTPStubURLProtocol.capturedRequests().isEmpty)

    let foreignEndpoint = try #require(URL(string: foreignOrigin + "/agent/v1/scripts/results"))
    for plan in [
      fixture.http(fixture.pending, responseURL: foreignEndpoint),
      fixture.http(fixture.pending, status: 307, headers: ["Location": foreignEndpoint.absoluteString]),
      fixture.http(fixture.pending, headers: ["Cache-Control": "max-age=30"]),
      fixture.http(fixture.pending, headers: ["Content-Type": "application/json; charset=utf-8"]),
      fixture.http(fixture.pending, headers: ["Content-Encoding": "identity"]),
      fixture.http(fixture.pending, headers: ["X-Fixture-Padding": String(repeating: "x", count: 16_384)]),
    ] {
      AgentHTTPStubURLProtocol.reset(defaultPlan: plan)
      await #expect(throws: AgentHTTPTransportError.invalidResponse) {
        _ = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
      }
      try fixture.expectRequest(fixture.request(["operation": "inspect"]))
    }
    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(fixture.pending + String(repeating: " ", count: 4_096)))
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
    }
    try fixture.expectRequest(fixture.request(["operation": "inspect"]))
  }

  @Test("readiness accepts a reply at the injected ingress bound but not one byte over")
  func scriptReadinessHonoursInjectedIngressBound() async throws {
    let limit = 512
    let fixture = try ScriptReadinessFixture(resultIngressBytes: UInt64(limit))
    let atBound = fixture.pending + String(repeating: " ", count: limit - fixture.pending.utf8.count)
    defer { AgentHTTPStubURLProtocol.reset() }

    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(atBound))
    let inspection = try await fixture.transport.inspectScriptReadiness(
      binding: fixture.binding, credential: fixture.credential
    )
    #expect(inspection.disposition.state == .pending)
    try fixture.expectRequest(fixture.request(["operation": "inspect"]))

    AgentHTTPStubURLProtocol.reset(defaultPlan: fixture.http(atBound + " "))
    await #expect(throws: AgentHTTPTransportError.responseTooLarge) {
      _ = try await fixture.transport.inspectScriptReadiness(binding: fixture.binding, credential: fixture.credential)
    }
    try fixture.expectRequest(fixture.request(["operation": "inspect"]))
  }
}

private struct ScriptReadinessFixture {
  let binding: ScriptReadinessBinding
  let transport: ScriptReadinessTransport
  let credential: DeviceSessionCredential
  let fence = "10000000-0000-4000-8000-000000000004"
  let publication = "10000000-0000-4000-8000-000000000005"

  init(resultIngressBytes: UInt64 = 2_048) throws {
    binding = try ScriptReadinessBinding(
      origin: "https://agent.example.invalid:8443",
      instanceID: "10000000-0000-4000-8000-000000000001",
      deviceID: "10000000-0000-4000-8000-000000000002",
      generation: "10000000-0000-4000-8000-000000000003"
    )
    transport = ScriptReadinessTransport(
      transport: try URLSessionAgentHTTPTransport(
        baseOrigin: #require(URL(string: binding.origin)), protocolClasses: [AgentHTTPStubURLProtocol.self]
      ),
      resultIngressBytes: resultIngressBytes
    )
    credential = try DeviceSessionCredential(bytes: Data(0...31))
  }

  var pending: String { reply(#""state":"pending","inspectionId":"\#(fence)""#) }
  var eligible: String { reply(#""state":"eligible","publicationId":"\#(publication)""#) }
  var eligibleInspection: String {
    reply(#""state":"eligible","inspectionId":"\#(fence)","publicationId":"\#(publication)""#)
  }

  func reply(_ fields: String) -> String {
    """
    { "scriptReadiness": {
      "instanceId":"\(binding.instanceID)", "deviceId":"\(binding.deviceID)",
      "bindingGeneration":"\(binding.generation)", \(fields)
    } }
    """
  }

  func http(
    _ body: String, status: Int = 200, headers: [String: String] = [:], responseURL: URL? = nil
  ) -> AgentHTTPStubPlan {
    let baseline = ["Content-Type": "application/json", "Cache-Control": "no-store"]
    return .http(
      statusCode: status, headers: baseline.merging(headers) { _, provided in provided },
      bodyChunks: [Data(body.utf8)], responseURL: responseURL
    )
  }

  func request(_ fields: [String: String]) -> [String: [String: String]] {
    ["scriptReadiness": [
      "instanceId": binding.instanceID, "deviceId": binding.deviceID, "bindingGeneration": binding.generation,
    ].merging(fields) { _, provided in provided }]
  }

  func expectRequest(_ expected: [String: [String: String]]) throws {
    let requests = AgentHTTPStubURLProtocol.capturedRequests()
    #expect(requests.count == 1)
    let request = try #require(requests.first)
    #expect(request.url?.absoluteString == "https://agent.example.invalid:8443/agent/v1/scripts/results")
    #expect(request.method == "POST")
    #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    #expect(request.contentType == "application/json")
    #expect(request.authorization == "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
    #expect(request.contentEncoding == nil)
    #expect(request.idempotencyKey == nil)
    let actual = try JSONDecoder().decode([String: [String: String]].self, from: request.body)
    #expect(actual == expected)
  }
}
