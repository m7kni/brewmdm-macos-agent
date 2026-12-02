import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import XCTest

@testable import BrewMDMReportingTransport

final class CustomAttributeRunOutputTests: XCTestCase {
  private let definitionId = "018f3f66-2bd9-7b70-8000-000000000001"

  func testCompleteOutputBecomesTheTypedValue() throws {
    try expect(.string, [
      ("engineering\n", .string("engineering")),
      ("  first\n\tsecond  \n", .string("first\n\tsecond")),
      ("true", .string("true")),
      ("42", .string("42")),
      ("https://example.com/a", .string("https://example.com/a")),
    ])
    try expect(.integer, [
      ("0\n", .integer(0)),
      ("      1\n", .integer(1)),
      ("-42", .integer(-42)),
      ("9007199254740991", .integer(9_007_199_254_740_991)),
    ])
    try expect(.boolean, [("true\n", .boolean(true)), ("False\n", .boolean(false))])
    try expect(.dateTime, [
      ("2026-11-30T10:00:00Z\n", .string("2026-11-30T10:00:00Z")),
      ("2026-03-01T00:30:00+01:00", .string("2026-02-28T23:30:00Z")),
      ("2026-11-30T22:00:00-05:30", .string("2026-12-01T03:30:00Z")),
      ("1583-01-01T00:00:00Z", .string("1583-01-01T00:00:00Z")),
    ])
  }

  func testOutputThatIsNotTheDeclaredTypeIsMissing() throws {
    try expectMissing(.string, ["", " \n\t\n", "a\u{0}b", "a\u{1B}[31mb", "a\u{85}b", "a\u{FFFD}b"])
    try expectMissing(.integer, [
      "", "+5", "007", "-0", "1.0", "5 GB", "1\n2", "\u{0661}",
      "9007199254740992", "-9007199254740992", "-9223372036854775808", "9223372036854775808",
    ])
    try expectMissing(.boolean, ["", "1", "yes", "true false"])
    try expectMissing(.dateTime, [
      "", "2026-11-30", "2026-11-30 10:00:00Z", "2026-11-30T10:00:00", "2026-11-30T10:00:00.5Z",
      "2026-11-30T10:00:00+0000", "2026-02-30T10:00:00Z", "2026-13-01T10:00:00Z", "2026-11-30T24:00:00Z",
      "2026-11-30T10:60:00Z", "2026-11-30T10:00:00+01:60", "2026-11-30T10:00:00+99:00",
      "9999-12-31T23:30:00-01:00", "1582-12-31T23:59:59Z", "1583-01-01T00:00:00+01:00", "0001-01-01T00:00:00+10:00",
    ])
  }

  func testAFailedTimedOutOrTruncatedRunHasNoValueHoweverPlausibleItsOutput() throws {
    let usable = CustomAttributeRunOutput(valueType: .integer, exitStatus: 0, standardOutput: "12", truncated: false)
    let nonZero = CustomAttributeRunOutput(valueType: .integer, exitStatus: 1, standardOutput: "12", truncated: false)
    let timedOut = CustomAttributeRunOutput(valueType: .integer, exitStatus: nil, standardOutput: "12", truncated: false)
    let truncated = CustomAttributeRunOutput(valueType: .integer, exitStatus: 0, standardOutput: "12", truncated: true)
    XCTAssertEqual(try collected(.integer, usable), .integer(12))
    XCTAssertEqual(try collected(.integer, nonZero), .null)
    XCTAssertEqual(try collected(.integer, timedOut), .null)
    XCTAssertEqual(try collected(.integer, truncated), .null)
  }

  func testAStringOverTheValueBoundIsMissingNotShortened() throws {
    let limit = Int(CustomAttributesLimitsV1.stringValueUtf8Bytes)
    let atLimit = String(repeating: "é", count: limit / 2)
    XCTAssertEqual(try collected(.string, run(.string, atLimit + "\n")), .string(atLimit))
    XCTAssertEqual(try collected(.string, run(.string, atLimit + "a")), .null)
  }

  func testValuesThatTogetherExceedTheReportBoundAreDroppedLongestFirst() throws {
    let count = Int(CustomAttributesLimitsV1.maximumDefinitions)
    let ids = (0..<count).map { String(format: "018f3f66-2bd9-7b70-8000-%012lx", $0) }
    let records = ids.map { #"{"definitionId":"\#($0)","name":"Attribute","valueType":"string"}"# }.joined(separator: ",")
    let definitions = try CustomAttributesProtocolV1.decodeDefinitions(Data("""
    {"hashRevision":"brewmdm.custom-attribute-definitions/v1","revision":1,"issuedAt":"2026-11-30T09:00:00Z",\
    "definitions":[\(records)]}
    """.utf8))
    // Each quotation mark takes two bytes in the report, which puts the whole just over the bound.
    let long = String(repeating: "\"", count: Int(CustomAttributesLimitsV1.stringValueUtf8Bytes))
    let shorter = String(long.dropLast())
    var outputs = Dictionary(uniqueKeysWithValues: ids.map { ($0, run(.string, long)) })
    outputs[ids[0]] = run(.string, shorter)
    outputs[ids[count - 1]] = run(.string, shorter)

    let report = try CustomAttributeDataOnlyValues.collectFromOutputs(
      definitions, outputs: outputs, collectedAt: "2026-11-30T10:00:00Z"
    )

    XCTAssertEqual(report.values.map(\.definitionId), ids)
    XCTAssertEqual(report.values.first?.value, .string(shorter))
    XCTAssertEqual(report.values.last?.value, .string(shorter))
    let missing = report.values.filter { $0.value == .null }.count
    XCTAssertEqual(missing, 1)
    XCTAssertEqual(report.values.filter { $0.value == .string(long) }.count, count - 2 - missing)
    XCTAssertLessThanOrEqual(try JSONEncoder().encode(report).count, Int(CustomAttributesLimitsV1.outerIngressBytes))
  }

  func testARunPublishedWithAnotherTypeDoesNotFillTheDefinition() throws {
    XCTAssertEqual(try collected(.string, run(.integer, "12")), .null)
    XCTAssertEqual(try collected(.integer, run(.string, "12")), .null)
  }

  func testOutputForAnUndeliveredDefinitionIsDropped() throws {
    let values = try CustomAttributeDataOnlyValues.collectFromOutputs(
      definitions(.string),
      outputs: ["018f3f66-2bd9-7b70-8000-0000000000ff": run(.string, "other")],
      collectedAt: "2026-11-30T10:00:00Z"
    )
    XCTAssertEqual(values.values.map(\.definitionId), [definitionId])
    XCTAssertEqual(values.values.map(\.value), [.null])
  }

  func testTheReportCarriesCollectedValuesAndNullWithoutACollector() async throws {
    let body = definitionsBody(.string)
    let collecting = CustomAttributeRecordingTransport(definitions: body)
    let output = run(.string, "engineering\n")
    let id = definitionId
    try await CustomAttributeReportClient.withOutputs(
      sessionAcquirer: CustomAttributeSessionAcquirer(),
      transport: collecting,
      now: { "2026-11-30T10:00:00Z" },
      outputs: { [id: output] }
    ).report()
    XCTAssertEqual(try collecting.reported().values.map(\.value), [.string("engineering")])

    let without = CustomAttributeRecordingTransport(definitions: body)
    let makeReporter = CustomAttributeReportClient.init(sessionAcquirer:transport:now:)
    try await makeReporter(CustomAttributeSessionAcquirer(), without, { "2026-11-30T10:00:00Z" }).report()
    XCTAssertEqual(try without.reported().values.map(\.value), [.null])
  }

  private func expect(
    _ type: CustomAttributeValueTypeV1, _ cases: [(output: String, value: CustomAttributeJSONValueV1)]
  ) throws {
    for item in cases {
      XCTAssertEqual(try collected(type, run(type, item.output)), item.value, "\(type) \(item.output.debugDescription)")
    }
  }

  private func expectMissing(_ type: CustomAttributeValueTypeV1, _ outputs: [String]) throws {
    for output in outputs {
      XCTAssertEqual(try collected(type, run(type, output)), .null, "\(type) \(output.debugDescription)")
    }
  }

  private func run(_ type: CustomAttributeValueTypeV1, _ output: String) -> CustomAttributeRunOutput {
    CustomAttributeRunOutput(valueType: type, exitStatus: 0, standardOutput: output, truncated: false)
  }

  private func collected(
    _ type: CustomAttributeValueTypeV1, _ output: CustomAttributeRunOutput
  ) throws -> CustomAttributeJSONValueV1? {
    let values = try CustomAttributeDataOnlyValues.collectFromOutputs(
      definitions(type), outputs: [definitionId: output], collectedAt: "2026-11-30T10:00:00Z"
    )
    return values.values.first?.value
  }

  private func definitions(_ type: CustomAttributeValueTypeV1) throws -> CustomAttributeDefinitionsV1 {
    try CustomAttributesProtocolV1.decodeDefinitions(definitionsBody(type))
  }

  private func definitionsBody(_ type: CustomAttributeValueTypeV1) -> Data {
    Data("""
    {"hashRevision":"brewmdm.custom-attribute-definitions/v1","revision":1,"issuedAt":"2026-11-30T09:00:00Z",\
    "definitions":[{"definitionId":"\(definitionId)","name":"Department","valueType":"\(type.rawValue)"}]}
    """.utf8)
  }
}

private struct CustomAttributeSessionAcquirer: DeviceSessionAcquiring {
  func acquireSession() throws -> DeviceSessionCredential { try .init(bytes: Data(0 ..< 32)) }
}

private final class CustomAttributeRecordingTransport: AgentHTTPTransport, @unchecked Sendable {
  private let definitions: Data
  private let lock = NSLock()
  private var stored: Data?

  init(definitions: Data) { self.definitions = definitions }

  func reported() throws -> CustomAttributeValuesV1 {
    try CustomAttributesProtocolV1.decodeValues(try XCTUnwrap(lock.withLock { stored }))
  }

  func customAttributeDefinitions(credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: definitions)
  }

  func customAttributeValues(body: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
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
  func catalogueRequest(body _: Data, idempotencyKey _: String, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
}
