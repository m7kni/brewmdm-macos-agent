import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMReportingTransport

@Suite("Homebrew containment report client")
struct HomebrewContainmentReportClientTests {
  @Test("canonicalizes once and retries the retained authenticated report bytes")
  func retainsExactBytesAcrossRetry() async throws {
    let report = containmentReport()
    let sessions = ContainmentTestSessions()
    let transport = ContainmentTestTransport(results: [
      .failure(AgentHTTPTransportError.transportFailed),
      .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try receipt(
        executionID: report.executionId,
        status: "committed"
      ))),
    ])
    let sleeps = ContainmentTestSleeps()
    let client = HomebrewContainmentReportClient(
      sessionAcquirer: sessions,
      transport: transport,
      retryPolicy: ReportingRetryPolicy(
        now: { Date(timeIntervalSince1970: 1_785_744_000) },
        random: { 0.5 }
      ),
      sleep: { delay in await sleeps.record(delay) }
    )

    let result = try await client.report(report)

    #expect(result.status == .committed)
    #expect(result.receipt.executionID == report.executionId)
    #expect(result.receipt.complianceStatus == .compliant)
    #expect(result.receipt.outcome == nil)
    #expect(await sessions.count == 1)
    let bodies = await transport.bodies
    #expect(bodies.count == 2)
    #expect(bodies[0] == bodies[1])
    #expect(try decodeHomebrewContainmentReportV1(bodies[0]) == report)
    #expect(await sleeps.values == [2.5])
  }

  @Test("reacquires once after unauthorized and honours bounded retry responses")
  func reacquiresAndRetries() async throws {
    let report = containmentReport()
    let sessions = ContainmentRetryingSessions(results: [
      .failure(.retryable(
        retryAfter: DeviceSessionRetryAfter(delaySeconds: 600)
      )),
      .success(try DeviceSessionCredential(bytes: Data(0 ..< 32))),
      .success(try DeviceSessionCredential(bytes: Data(32 ..< 64))),
    ])
    let transport = ContainmentTestTransport(results: [
      .success(AgentHTTPResponse(statusCode: 503, retryAfter: "600", body: Data())),
      .success(AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())),
      .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try receipt(
        executionID: report.executionId,
        status: "replayed",
        complianceStatus: "non-compliant"
      ))),
    ])
    let sleeps = ContainmentTestSleeps()
    let client = HomebrewContainmentReportClient(
      sessionAcquirer: sessions,
      transport: transport,
      retryPolicy: ReportingRetryPolicy(
        now: { Date(timeIntervalSince1970: 1_785_744_000) },
        random: { 0 }
      ),
      sleep: { delay in await sleeps.record(delay) }
    )

    let result = try await client.report(report)

    #expect(result.status == .replayed)
    #expect(result.receipt.complianceStatus == .nonCompliant)
    #expect(result.receipt.outcome == nil)
    #expect(await sessions.count == 3)
    #expect(await sessions.invalidationCount == 1)
    #expect(await transport.bodies.count == 3)
    #expect(await sleeps.values == [600, 600])
  }

  @Test("a gateway failure retries the exact retained report", arguments: [502, 504])
  func gatewayFailureRetriesContainment(_ status: Int) async throws {
    let report = containmentReport()
    let transport = ContainmentTestTransport(results: [
      .success(AgentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())),
      .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try receipt(
        executionID: report.executionId,
        status: "replayed"
      ))),
    ])
    let sleeps = ContainmentTestSleeps()
    let client = HomebrewContainmentReportClient(
      sessionAcquirer: ContainmentTestSessions(),
      transport: transport,
      retryPolicy: ReportingRetryPolicy(random: { 0.5 }),
      sleep: { delay in await sleeps.record(delay) }
    )

    let result = try await client.report(report)

    #expect(result.status == .replayed)
    let bodies = await transport.bodies
    try #require(bodies.count == 2)
    #expect(bodies[0] == bodies[1])
    #expect(await sleeps.values == [2.5])
  }

  @Test("accepts an optional closed receipt outcome and rejects an unknown one")
  func receiptOutcomeIsOptionalAndClosed() async throws {
    let report = containmentReport()
    let valid = try receipt(executionID: report.executionId, status: "committed", complianceStatus: "non-compliant", outcome: .containmentBreach)
    let presentClient = HomebrewContainmentReportClient(sessionAcquirer: ContainmentTestSessions(), transport: ContainmentTestTransport(results: [.success(.init(statusCode: 200, retryAfter: nil, body: valid))]), sleep: { _ in })
    #expect(try await presentClient.report(report).receipt.outcome == .containmentBreach)

    let absentClient = HomebrewContainmentReportClient(sessionAcquirer: ContainmentTestSessions(), transport: ContainmentTestTransport(results: [.success(.init(statusCode: 200, retryAfter: nil, body: try receipt(executionID: report.executionId, status: "committed")))]), sleep: { _ in })
    #expect(try await absentClient.report(report).receipt.outcome == nil)

    let unknown = Data(#"{"status":"committed","receipt":{"executionId":"\#(report.executionId)","acceptedAt":"2026-08-03T08:00:01Z","complianceStatus":"non-compliant","outcome":"unknown"}}"#.utf8)
    let unknownClient = HomebrewContainmentReportClient(sessionAcquirer: ContainmentTestSessions(), transport: ContainmentTestTransport(results: [.success(.init(statusCode: 200, retryAfter: nil, body: unknown))]), sleep: { _ in })
    await #expect(throws: HomebrewContainmentReportError.terminal) { _ = try await unknownClient.report(report) }
  }

  @Test("fails closed before acquisition for reports which cannot round-trip through the protocol")
  func rejectsInvalidReportBeforeAcquisition() async throws {
    var report = containmentReport()
    report.unexpectedChanges = [
      HomebrewContainmentChangeV1(
        reference: .init(kind: .formula, identity: "homebrew/core/zlib"),
        change: .added,
        admission: .admitted
      ),
      HomebrewContainmentChangeV1(
        reference: .init(kind: .cask, identity: "homebrew/cask/firefox"),
        change: .added,
        admission: .admitted
      ),
    ]
    let sessions = ContainmentTestSessions()
    let transport = ContainmentTestTransport(results: [])
    let client = HomebrewContainmentReportClient(
      sessionAcquirer: sessions,
      transport: transport,
      sleep: { _ in }
    )

    await #expect(throws: HomebrewContainmentReportError.invalidReport) {
      _ = try await client.report(report)
    }
    #expect(await sessions.count == 0)
    #expect(await transport.bodies.isEmpty)
  }

  @Test("rejects unknown duplicate and cross-execution receipt material without reflecting it")
  func strictReceiptAndFixedErrors() async throws {
    let report = containmentReport()
    let secret = "containment-evidence-must-not-escape"
    let malformed = Data(
      #"{"status":"committed","receipt":{"executionId":"01234567-89ab-cdef-0123-456789abcdef","acceptedAt":"2026-08-03T08:00:01Z","complianceStatus":"compliant","unknown":""}}"#.utf8
    )
    let duplicate = Data(
      #"{"status":"committed","receipt":{"executionId":"01234567-89ab-cdef-0123-456789abcdef","execution\u0049d":"01234567-89ab-cdef-0123-456789abcdef","acceptedAt":"2026-08-03T08:00:01Z","complianceStatus":"compliant"}}"#.utf8
    )
    let crossExecution = try receipt(
      executionID: "01234567-89ab-cdef-0123-456789abcdee",
      status: "committed"
    )
    for body in [malformed, duplicate, crossExecution] {
      let client = HomebrewContainmentReportClient(
        sessionAcquirer: ContainmentTestSessions(),
        transport: ContainmentTestTransport(results: [
          .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: body)),
        ]),
        sleep: { _ in }
      )
      do {
        _ = try await client.report(report)
        Issue.record("expected a terminal receipt rejection")
      } catch {
        #expect(error as? HomebrewContainmentReportError == .terminal)
        #expect(!String(describing: error).contains(secret))
        #expect(!String(reflecting: error).contains(secret))
      }
    }
  }
}

private actor ContainmentTestSessions: DeviceSessionAcquiring {
  private(set) var count = 0

  func acquireSession() throws -> DeviceSessionCredential {
    count += 1
    return try DeviceSessionCredential(bytes: Data(0 ..< 32))
  }
}

private actor ContainmentRetryingSessions: DeviceSessionAcquiring {
  private var results: [Result<DeviceSessionCredential, DeviceSessionAcquisitionError>]
  private(set) var count = 0
  private(set) var invalidationCount = 0

  init(results: [Result<DeviceSessionCredential, DeviceSessionAcquisitionError>]) {
    self.results = results
  }

  func acquireSession() throws -> DeviceSessionCredential {
    count += 1
    return try results.removeFirst().get()
  }

  func invalidateSession(rejectedCredential _: DeviceSessionCredential) {
    invalidationCount += 1
  }
}

private actor ContainmentTestTransport: AgentHTTPTransport {
  private var results: [Result<AgentHTTPResponse, any Error>]
  private(set) var bodies: [Data] = []

  init(results: [Result<AgentHTTPResponse, any Error>]) {
    self.results = results
  }

  func challenge(body: Data) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  func session(body: Data, idempotencyKey: String) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  func inventory(body: Data, credential: DeviceSessionCredential) throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  func containment(
    body: Data,
    credential: DeviceSessionCredential
  ) throws -> AgentHTTPResponse {
    bodies.append(body)
    return try results.removeFirst().get()
  }
}

private actor ContainmentTestSleeps {
  private(set) var values: [TimeInterval] = []

  func record(_ value: TimeInterval) {
    values.append(value)
  }
}

private func containmentReport() -> HomebrewContainmentReportV1 {
  HomebrewContainmentReportV1(
    executionId: "01234567-89ab-cdef-0123-456789abcdef",
    operation: .install,
    target: .init(kind: .cask, identity: "homebrew/cask/firefox"),
    effectiveRevision: 1,
    authenticatedEnvelopeDigest: digest(0x11),
    planDigest: digest(0x22),
    preStateDigest: digest(0x33),
    postStateDigest: digest(0x44),
    outcome: .executedContained,
    unexpectedChanges: []
  )
}

private func digest(_ byte: UInt8) -> String {
  Data(repeating: byte, count: Int(HomebrewContainmentReportV1Limits.digestBytes))
    .base64EncodedString()
    .replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_")
    .replacingOccurrences(of: "=", with: "")
}

private func receipt(
  executionID: String,
  status: String,
  complianceStatus: String = "compliant",
  outcome: HomebrewContainmentOutcomeV1? = nil
) throws -> Data {
  var receipt: [String: String] = ["executionId": executionID, "acceptedAt": "2026-08-03T08:00:01.123456Z", "complianceStatus": complianceStatus]
  if let outcome { receipt["outcome"] = outcome.rawValue }
  return try JSONSerialization.data(
    withJSONObject: [
      "status": status,
      "receipt": receipt,
    ],
    options: [.sortedKeys]
  )
}
