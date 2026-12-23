import BrewMDMPolicy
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

@Test("exact-value redaction spans capture chunks before the output gateway")
func exactValueRedactionSpansChunks() {
  let syntheticMarker = "__BREWMDM_SYNTHETIC_SECRET_MARKER__"
  let raw = Data("warning:\(syntheticMarker):error".utf8)
  #expect(raw.range(of: Data(syntheticMarker.utf8)) != nil)

  var redactor = HomebrewStreamingExactValueRedactor(values: [syntheticMarker])
  var captured = Data()
  for chunk in [
    Data("warning:__BREWMDM_SYNTHETIC_".utf8),
    Data("SECRET_".utf8),
    Data("MARKER__:error".utf8),
  ] {
    chunk.withUnsafeBytes { bytes in
      redactor.consume(bytes) { captured.append(contentsOf: $0) }
    }
  }
  redactor.finish { captured.append(contentsOf: $0) }

  #expect(captured.range(of: Data(syntheticMarker.utf8)) == nil)
  #expect(String(decoding: captured, as: UTF8.self) == "warning:[REDACTED]:error")
}

@Test("endpoint secrets stage only in volatile environment state and produce a value-free receipt")
func endpointSecretContextIsVolatileAndValueFree() throws {
  let syntheticMarker = "__BREWMDM_SYNTHETIC_SECRET_MARKER__"
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
    Data(repeating: 0x42, count: Int(CommandLimitsV1.digestBytes))
  )
  let delivery = EndpointSecretDeliveryV1(
    operationId: "10000000-0000-4000-8000-000000000001",
    deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
    offerDigest: digest,
    deliveryId: "30000000-0000-4000-8000-000000000001",
    bindings: [
      .init(
        secretId: "40000000-0000-4000-8000-000000000001",
        revisionId: "50000000-0000-4000-8000-000000000001",
        environmentVariableName: "BREWMDM_SYNTHETIC_TEST_VALUE",
        wrappedValue: syntheticMarker
      ),
    ]
  )

  let context = try HomebrewEndpointSecretContext(delivery: delivery, acceptedAt: 10)
  let specification = try HomebrewProcessSpecification(
    operation: .install,
    target: .init(kind: .formula, identity: "homebrew/core/example")
  )
  let receiptBytes = try JSONEncoder().encode(#require(context.receipt))

  #expect(context.environment["BREWMDM_SYNTHETIC_TEST_VALUE"] == syntheticMarker)
  #expect(!specification.arguments.contains(where: { $0.contains(syntheticMarker) }))
  #expect(receiptBytes.range(of: Data(syntheticMarker.utf8)) == nil)
  #expect(context.description == "HomebrewEndpointSecretContext(<redacted>)")
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == before)
}

@Test("endpoint secret overlay cannot replace package execution containment keys")
func endpointSecretOverlayCannotReplacePackageContainmentKeys() {
  let protected = HomebrewProcessEnvironment.packageExecutionProtected(
    accountName: "agent-user",
    serviceHomeDirectory: "/private/var/db/brewmdm",
    executionHomeDirectory: "/private/var/db/brewmdm/package-homes/unique",
    temporaryDirectory: "/private/tmp/brewmdm/"
  )
  var environment = protected
  environment.merge([
    "HOME": "/tmp/secret-home",
    "HOMEBREW_USER_CONFIG_HOME": "/tmp/secret-config",
    "HOMEBREW_CACHE": "/tmp/secret-cache",
    "HOMEBREW_LOGS": "/tmp/secret-logs",
    "PATH": "/tmp/secret-path",
    "TMPDIR": "/tmp/secret-tmp",
    "GIT_CONFIG_GLOBAL": "/tmp/secret-gitconfig",
    "XDG_CONFIG_HOME": "/tmp/secret-xdg-config",
    "XDG_STATE_HOME": "/tmp/secret-xdg-state",
    "BREWMDM_SYNTHETIC_TEST_VALUE": "__BREWMDM_SYNTHETIC_SECRET_MARKER__",
  ]) { _, secret in secret }
  environment.merge(protected) { _, protected in protected }

  #expect(environment["BREWMDM_SYNTHETIC_TEST_VALUE"] == "__BREWMDM_SYNTHETIC_SECRET_MARKER__")
  #expect(environment["HOME"] == protected["HOME"])
  #expect(environment["HOMEBREW_USER_CONFIG_HOME"] == protected["HOMEBREW_USER_CONFIG_HOME"])
  #expect(environment["HOMEBREW_CACHE"] == protected["HOMEBREW_CACHE"])
  #expect(environment["HOMEBREW_LOGS"] == protected["HOMEBREW_LOGS"])
  #expect(environment["PATH"] == protected["PATH"])
  #expect(environment["TMPDIR"] == protected["TMPDIR"])
  #expect(environment["GIT_CONFIG_GLOBAL"] == "/dev/null")
  #expect(environment["XDG_CONFIG_HOME"] == protected["HOME"])
  #expect(environment["XDG_STATE_HOME"] == protected["HOME"])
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

// Homebrew 7.0.22's refusal of `--force-bottle` for a formula with no bottle.
private let missingBottleRefusal =
  "Error: `--force-bottle` passed but example/tap/widget has no bottle!\n"

private func failureCategories(
  stderr: String, named header: String?, stdout: String = ""
) -> [String] {
  let server = ServerOutputCategories()
  server.record(header)
  var gateway = HomebrewOperationOutputGateway()
  Data(stdout.utf8).withUnsafeBytes { gateway.consume($0, stream: .stdout) }
  Data(stderr.utf8).withUnsafeBytes { gateway.consume($0, stream: .stderr) }
  return gateway.finish(termination: .exitedNonZero, server: server).summary.stderrCategories
}

@Test("a missing bottle has its own category where the server accepts it")
func outputGatewayNamesAMissingBottle() {
  #expect(
    failureCategories(stderr: missingBottleRefusal, named: "failure-missing-bottle")
      == ["failure-missing-bottle"])
}

@Test("a server that did not name the category is sent the unclassified failure")
func outputGatewayKeepsTheOlderCategoryForAnOlderServer() {
  for header in [nil, "", "failure-something-else"] {
    #expect(failureCategories(stderr: missingBottleRefusal, named: header) == ["failure-generic"])
  }
}

@Test("nothing but Homebrew's own refusal is called a missing bottle")
func outputGatewayDoesNotGuessAMissingBottle() {
  for stderr in [
    "Error: widget: the download has no bottle manifest\n",
    "Error: `--force-bottle` passed but the download failed\n",
    "Error: no bottle available!\n",
  ] {
    #expect(
      !failureCategories(
        stderr: stderr, named: "failure-missing-bottle", stdout: missingBottleRefusal
      ).contains("failure-missing-bottle"))
  }
}
