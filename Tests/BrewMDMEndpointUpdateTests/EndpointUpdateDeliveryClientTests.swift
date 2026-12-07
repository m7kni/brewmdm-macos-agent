import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMEndpointUpdate

#if BREWMDM_BUILD_VARIANT_TEST
  import BrewMDMProtocolTestTrust
#endif

private let pollAfterSeconds = EndpointUpdateRolloutLimitsV1.assignmentPollIntervalFloorSeconds

@Suite("endpoint update delivery client")
struct EndpointUpdateDeliveryClientTests {
  @Test("resolve sends the closed request and strictly decodes an idle assignment")
  func resolvesIdleAssignment() async throws {
    let transport = EndpointUpdateTestTransport(
      response: EndpointUpdateHTTPResponse(
        statusCode: 200,
        contentType: "application/json",
        contentEncoding: nil,
        cacheControl: "no-store",
        body: Data(
          #"{"assignment":null,"rollbackAssignment":null,"pollAfterSeconds":\#(pollAfterSeconds)}"#
            .utf8)
      ))
    let client = EndpointUpdateDeliveryClient(transport: transport)

    let response = try await client.resolve()

    #expect(response.assignment == nil)
    #expect(response.rollbackAssignment == nil)
    #expect(response.pollAfterSeconds == pollAfterSeconds)
    #expect(
      await transport.requests() == [
        EndpointUpdateHTTPRequest(
          method: .get,
          path: "/agent/v1/endpoint-update/resolve",
          contentType: nil,
          body: nil
        )
      ])
  }

  @Test("stage receipt sends the exact closed request")
  func reportsStaged() async throws {
    let transport = EndpointUpdateTestTransport(
      response: EndpointUpdateHTTPResponse(
        statusCode: 204,
        contentType: nil,
        contentEncoding: nil,
        cacheControl: "no-store",
        body: Data()
      ))
    let client = EndpointUpdateDeliveryClient(transport: transport)

    try await client.reportStaged(manifestID: "00000000-0000-4000-8000-000000000001")

    #expect(
      await transport.requests() == [
        EndpointUpdateHTTPRequest(
          method: .post,
          path: "/agent/v1/endpoint-update/stages",
          contentType: "application/json",
          body: Data(#"{"manifestId":"00000000-0000-4000-8000-000000000001"}"#.utf8)
        )
      ])
  }

  @Test("terminal outcome sends the exact closed request")
  func reportsTerminalOutcome() async throws {
    let transport = EndpointUpdateTestTransport(
      response: EndpointUpdateHTTPResponse(
        statusCode: 204,
        contentType: nil,
        contentEncoding: nil,
        cacheControl: "no-store",
        body: Data()
      ))
    let client = EndpointUpdateDeliveryClient(transport: transport)

    try await client.reportTerminalOutcome(
      manifestID: "00000000-0000-4000-8000-000000000001",
      outcome: .failed,
      failure: EndpointUpdateFailureV1(stage: .apply, cause: .installerFailed)
    )

    #expect(
      await transport.requests() == [
        EndpointUpdateHTTPRequest(
          method: .post,
          path: "/agent/v1/endpoint-update/outcomes",
          contentType: "application/json",
          body: Data(
            #"{"failure":{"cause":"installer-failed","stage":"apply"},"manifestId":"00000000-0000-4000-8000-000000000001","outcome":"failed"}"#
              .utf8)
        )
      ])
  }

  @Test("refusal sends the exact closed request")
  func reportsRefusal() async throws {
    let transport = EndpointUpdateTestTransport(
      response: EndpointUpdateHTTPResponse(
        statusCode: 204,
        contentType: nil,
        contentEncoding: nil,
        cacheControl: "no-store",
        body: Data()
      ))
    let client = EndpointUpdateDeliveryClient(transport: transport)

    try await client.reportRefusal(
      manifestID: "00000000-0000-4000-8000-000000000001",
      stage: .admission,
      cause: .signatureMismatch
    )

    #expect(
      await transport.requests() == [
        EndpointUpdateHTTPRequest(
          method: .post,
          path: "/agent/v1/endpoint-update/refusals",
          contentType: "application/json",
          body: Data(
            #"{"cause":"signature-mismatch","manifestId":"00000000-0000-4000-8000-000000000001","stage":"admission"}"#
              .utf8)
        )
      ])
  }

  @Test("an applied outcome sends failure as an explicit null, never omitted")
  func appliedOutcomeSendsExplicitNullFailure() async throws {
    let transport = EndpointUpdateTestTransport(
      response: EndpointUpdateHTTPResponse(
        statusCode: 204,
        contentType: nil,
        contentEncoding: nil,
        cacheControl: "no-store",
        body: Data()
      ))
    let client = EndpointUpdateDeliveryClient(transport: transport)

    try await client.reportTerminalOutcome(
      manifestID: "00000000-0000-4000-8000-000000000001",
      outcome: .applied,
      failure: nil
    )

    // The schema requires the key, so `encodeIfPresent`-style omission would be
    // a 400. See m7kni/brewmdm-protocol docs/protocol-batch-2026-08-10.md section 2.3.
    #expect(
      await transport.requests() == [
        EndpointUpdateHTTPRequest(
          method: .post,
          path: "/agent/v1/endpoint-update/outcomes",
          contentType: "application/json",
          body: Data(
            #"{"failure":null,"manifestId":"00000000-0000-4000-8000-000000000001","outcome":"applied"}"#
              .utf8)
        )
      ])
  }

  @Test("a mis-paired outcome is refused locally, not as a 400")
  func misPairedOutcomeIsRefusedLocally() async throws {
    let transport = EndpointUpdateTestTransport(
      response: EndpointUpdateHTTPResponse(
        statusCode: 204,
        contentType: nil,
        contentEncoding: nil,
        cacheControl: "no-store",
        body: Data()
      ))
    let client = EndpointUpdateDeliveryClient(transport: transport)

    await #expect(throws: EndpointUpdateDeliveryError.invalidRequest) {
      try await client.reportTerminalOutcome(
        manifestID: "00000000-0000-4000-8000-000000000001",
        outcome: .applied,
        failure: EndpointUpdateFailureV1(stage: .apply, cause: .installerFailed)
      )
    }
    await #expect(throws: EndpointUpdateDeliveryError.invalidRequest) {
      try await client.reportTerminalOutcome(
        manifestID: "00000000-0000-4000-8000-000000000001",
        outcome: .failed,
        failure: nil
      )
    }
    #expect(await transport.requests().isEmpty)
  }

  #if BREWMDM_BUILD_VARIANT_TEST
    @Test("resolve strictly decodes a forward assignment")
    func resolvesForwardAssignment() async throws {
      let fixture = try EndpointUpdatePublishedTestVectorsV1.endpointUpdateV1()
      let manifest = try JSONEncoder().encode(fixture.manifest)
      let body = Data(
        #"{"assignment":{"manifest":\#(String(decoding: manifest, as: UTF8.self))},"rollbackAssignment":null,"pollAfterSeconds":\#(pollAfterSeconds)}"#
          .utf8
      )
      let client = EndpointUpdateDeliveryClient(
        transport: EndpointUpdateTestTransport(response: resolveResponse(body: body)))

      let response = try await client.resolve()

      #expect(response.assignment?.manifest == fixture.manifest)
      #expect(response.rollbackAssignment == nil)
    }

    @Test("resolve strictly decodes a rollback assignment")
    func resolvesRollbackAssignment() async throws {
      let fixture = try EndpointUpdatePublishedTestVectorsV1.endpointUpdateV1()
      let directive = try JSONEncoder().encode(fixture.rollbackDirective)
      let manifest = try JSONEncoder().encode(fixture.rollbackManifest)
      let body = Data(
        #"{"assignment":null,"rollbackAssignment":{"directive":\#(String(decoding: directive, as: UTF8.self)),"destinationManifest":\#(String(decoding: manifest, as: UTF8.self))},"pollAfterSeconds":\#(pollAfterSeconds)}"#
          .utf8
      )
      let client = EndpointUpdateDeliveryClient(
        transport: EndpointUpdateTestTransport(response: resolveResponse(body: body)))

      let response = try await client.resolve()

      #expect(response.assignment == nil)
      #expect(response.rollbackAssignment?.directive == fixture.rollbackDirective)
      #expect(response.rollbackAssignment?.destinationManifest == fixture.rollbackManifest)
    }
  #endif

  @Test("unexpected status wins before header and body validation")
  func rejectsUnexpectedStatusFirst() async {
    let response = EndpointUpdateHTTPResponse(
      statusCode: 503,
      contentType: nil,
      contentEncoding: "br",
      cacheControl: nil,
      body: Data("private failure".utf8)
    )
    let client = EndpointUpdateDeliveryClient(
      transport: EndpointUpdateTestTransport(response: response))

    await #expect(throws: EndpointUpdateDeliveryError.unexpectedStatus(503)) {
      try await client.resolve()
    }
  }

  @Test(
    "resolve rejects missing combined or wrong response headers",
    arguments: [
      (nil, nil, "no-store", EndpointUpdateDeliveryError.resolveContentTypeMismatch),
      ("application/json, application/json", nil, "no-store", .resolveContentTypeMismatch),
      ("application/json", "identity", "no-store", .resolveContentEncodingPresent),
      ("application/json", nil, "no-cache", .resolveCacheControlMismatch),
    ])
  func rejectsResolveHeaders(
    contentType: String?, contentEncoding: String?, cacheControl: String?,
    reason: EndpointUpdateDeliveryError
  ) async {
    let response = EndpointUpdateHTTPResponse(
      statusCode: 200,
      contentType: contentType,
      contentEncoding: contentEncoding,
      cacheControl: cacheControl,
      body: Data(
        #"{"assignment":null,"rollbackAssignment":null,"pollAfterSeconds":\#(pollAfterSeconds)}"#
          .utf8)
    )
    let client = EndpointUpdateDeliveryClient(
      transport: EndpointUpdateTestTransport(response: response))

    await #expect(throws: reason) {
      try await client.resolve()
    }
  }

  @Test(
    "strict resolve failures remain closed",
    arguments: [
      Data("not-json".utf8),
      Data(repeating: 0x20, count: EndpointUpdateLimitsV1.outerIngressBytes + 1),
      Data(
        #"{"assignment":null,"assignment":null,"rollbackAssignment":null,"pollAfterSeconds":\#(pollAfterSeconds)}"#
          .utf8),
      Data(
        #"{"assignment":null,"rollbackAssignment":null,"pollAfterSeconds":\#(pollAfterSeconds - 1)}"#
          .utf8),
      Data(
        #"{"assignment":null,"rollbackAssignment":null,"pollAfterSeconds":\#(pollAfterSeconds),"extra":true}"#.utf8),
    ])
  func rejectsInvalidResolveBody(body: Data) async {
    let client = EndpointUpdateDeliveryClient(
      transport: EndpointUpdateTestTransport(response: resolveResponse(body: body)))

    await #expect(throws: EndpointUpdateDeliveryError.strictDecodeFailed) {
      try await client.resolve()
    }
  }

  #if BREWMDM_BUILD_VARIANT_TEST
    @Test("resolve rejects simultaneous forward and rollback assignments")
    func rejectsDualAssignment() async throws {
      let fixture = try EndpointUpdatePublishedTestVectorsV1.endpointUpdateV1()
      let forward = String(decoding: try JSONEncoder().encode(fixture.manifest), as: UTF8.self)
      let directive = String(
        decoding: try JSONEncoder().encode(fixture.rollbackDirective), as: UTF8.self)
      let destination = String(
        decoding: try JSONEncoder().encode(fixture.rollbackManifest), as: UTF8.self)
      let body = Data(
        #"{"assignment":{"manifest":\#(forward)},"rollbackAssignment":{"directive":\#(directive),"destinationManifest":\#(destination)},"pollAfterSeconds":\#(pollAfterSeconds)}"#
          .utf8
      )
      let client = EndpointUpdateDeliveryClient(
        transport: EndpointUpdateTestTransport(response: resolveResponse(body: body)))

      await #expect(throws: EndpointUpdateDeliveryError.strictDecodeFailed) {
        try await client.resolve()
      }
    }
  #endif

  @Test("non-empty 204 response fails closed")
  func rejectsNonEmptyReceiptResponse() async {
    let response = EndpointUpdateHTTPResponse(
      statusCode: 204,
      contentType: nil,
      contentEncoding: nil,
      cacheControl: "no-store",
      body: Data("unexpected".utf8)
    )
    let client = EndpointUpdateDeliveryClient(
      transport: EndpointUpdateTestTransport(response: response))

    await #expect(throws: EndpointUpdateDeliveryError.strictDecodeFailed) {
      try await client.reportStaged(manifestID: "00000000-0000-4000-8000-000000000001")
    }
  }

  @Test("invalid manifest identity fails before transport")
  func rejectsInvalidManifestIdentityBeforeTransport() async {
    let transport = EndpointUpdateTestTransport(response: resolveResponse(body: Data()))
    let client = EndpointUpdateDeliveryClient(transport: transport)

    await #expect(throws: EndpointUpdateDeliveryError.invalidRequest) {
      try await client.reportStaged(manifestID: "not-a-uuid")
    }
    #expect(await transport.requests().isEmpty)
  }

  @Test("transport errors are closed and cancellation remains distinct")
  func closesTransportErrors() async {
    let failed = EndpointUpdateDeliveryClient(
      transport: ThrowingEndpointUpdateTestTransport(error: EndpointUpdateBoundaryFailure.failed))
    let cancelled = EndpointUpdateDeliveryClient(
      transport: ThrowingEndpointUpdateTestTransport(error: CancellationError()))

    await #expect(throws: EndpointUpdateDeliveryError.transportFailed) {
      try await failed.resolve()
    }
    await #expect(throws: EndpointUpdateDeliveryError.cancelled) {
      try await cancelled.resolve()
    }
  }

  @Test("authentication rejection remains visible to the session owner")
  func preservesAuthenticationRejection() async {
    let client = EndpointUpdateDeliveryClient(
      transport: ThrowingEndpointUpdateTestTransport(
        error: EndpointUpdateAuthenticationError.unauthorized
      ))

    await #expect(throws: EndpointUpdateAuthenticationError.unauthorized) {
      try await client.resolve()
    }
  }
}

private func resolveResponse(body: Data) -> EndpointUpdateHTTPResponse {
  EndpointUpdateHTTPResponse(
    statusCode: 200,
    contentType: "application/json",
    contentEncoding: nil,
    cacheControl: "no-store",
    body: body
  )
}

private actor EndpointUpdateTestTransport: EndpointUpdateHTTPTransport {
  private let response: EndpointUpdateHTTPResponse
  private var captured: [EndpointUpdateHTTPRequest] = []

  init(response: EndpointUpdateHTTPResponse) {
    self.response = response
  }

  func send(_ request: EndpointUpdateHTTPRequest) async throws -> EndpointUpdateHTTPResponse {
    captured.append(request)
    return response
  }

  func requests() -> [EndpointUpdateHTTPRequest] {
    captured
  }
}

private enum EndpointUpdateBoundaryFailure: Error {
  case failed
}

private struct ThrowingEndpointUpdateTestTransport: EndpointUpdateHTTPTransport {
  let error: any Error & Sendable

  func send(_ request: EndpointUpdateHTTPRequest) async throws -> EndpointUpdateHTTPResponse {
    throw error
  }
}
