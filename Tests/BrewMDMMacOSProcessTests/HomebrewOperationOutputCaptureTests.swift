import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Test("the gateway emits only deduplicated canonical categories")
func outputGatewayCanonicalizesClosedCategories() {
  var gateway = HomebrewOperationOutputGateway()
  let stdout = Data("Installing\nDownloading\nInstalling\n".utf8)
  let stderr = Data("Warning: network error\n".utf8)
  stdout.withUnsafeBytes { gateway.consume($0, stream: .stdout) }
  stderr.withUnsafeBytes { gateway.consume($0, stream: .stderr) }

  let capture = gateway.finish(termination: .exitedNonZero)

  #expect(capture.summary.stdoutCategories == ["progress-download", "progress-install"])
  #expect(capture.summary.stderrCategories == ["failure-generic", "failure-network", "warning"])
  #expect(capture.summary.termination == "exited-nonzero")
  #expect(!capture.truncated)
  #expect(!capture.succeeded)
}

@Test("the gateway keeps draining past its limits-derived capacity and truncates")
func outputGatewayTruncatesWithoutRetainingRawOutput() {
  var gateway = HomebrewOperationOutputGateway()
  let bytes = Data(repeating: UInt8(ascii: "x"), count: Int(OperationOutputLimitsV1.totalBytes) + 1)
  bytes.withUnsafeBytes { gateway.consume($0, stream: .stdout) }

  let capture = gateway.finish(termination: .succeeded)

  #expect(capture.summary.stdoutCategories == ["unrecognised"])
  #expect(capture.summary.stderrCategories.isEmpty)
  #expect(capture.truncated)
  #expect(capture.succeeded)
}

@Test("the protocol accepts a started journal record before capture begins")
func startedJournalRecordAllowsUnstartedCapture() throws {
  let digest = String(repeating: "A", count: 43)
  let object: [String: Any] = [
    "schemaId": OperationSchemaIDsV1.operation_journal_record,
    "protocolVersion": 1,
    "operationId": "10000000-0000-4000-8000-000000000001",
    "deliveryAttemptId": "20000000-0000-4000-8000-000000000001",
    "offerDigest": digest,
    "targetBinding": [
      "endpointId": "30000000-0000-4000-8000-000000000001",
      "deviceKeyId": "40000000-0000-4000-8000-000000000001",
      "deviceKeyFingerprint": digest,
      "authorityVersion": 1,
    ],
    "phase": "start-accepted",
    "policyIdentity": ["effectiveRevision": 1, "authenticatedEnvelopeDigest": digest],
    "preStateDigest": digest,
    "startReceiptDigest": digest,
    "containmentReportDigest": NSNull(),
    "resultDigest": NSNull(),
    "terminalDisposition": NSNull(),
    "failureReason": NSNull(),
    "outputCaptureStarted": false,
    "nextOutputOrdinal": 0,
    "updatedAt": 1,
  ]
  let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  #expect(try decodeOperationJournalRecordV1(bytes).outputCaptureStarted == false)
}
