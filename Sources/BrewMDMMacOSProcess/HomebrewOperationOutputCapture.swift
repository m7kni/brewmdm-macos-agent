import BrewMDMPolicy
import BrewMDMProtocol
import Foundation

package struct HomebrewEndpointSecretContext: Sendable,
  CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable
{
  package let environment: [String: String]
  package let redactionValues: [String]
  package let receipt: EndpointSecretReceiptV1?
  let mirrorAdmission: HomebrewVerifiedMirrorAdmission?

  package static let empty = HomebrewEndpointSecretContext(
    environment: [:], redactionValues: [], receipt: nil
  )

  private init(
    environment: [String: String],
    redactionValues: [String],
    receipt: EndpointSecretReceiptV1?,
    mirrorAdmission: HomebrewVerifiedMirrorAdmission? = nil
  ) {
    self.environment = environment
    self.redactionValues = redactionValues
    self.receipt = receipt
    self.mirrorAdmission = mirrorAdmission
  }

  package init(delivery: EndpointSecretDeliveryV1, acceptedAt: UInt64) throws {
    let bytes = try JSONEncoder().encode(delivery)
    guard try EndpointSecretProtocolV1.decodeDelivery(bytes) == delivery else {
      throw HomebrewEndpointSecretContextError.invalidDelivery
    }
    let environment = Dictionary(
      uniqueKeysWithValues: delivery.bindings.map {
        ($0.environmentVariableName, $0.wrappedValue)
      }
    )
    guard environment.count == delivery.bindings.count else {
      throw HomebrewEndpointSecretContextError.invalidDelivery
    }
    let receipt = EndpointSecretReceiptV1(
      operationId: delivery.operationId,
      deliveryAttemptId: delivery.deliveryAttemptId,
      offerDigest: delivery.offerDigest,
      deliveryId: delivery.deliveryId,
      bindings: delivery.bindings.map {
        EndpointSecretReceiptBindingV1(
          secretId: $0.secretId,
          revisionId: $0.revisionId,
          environmentVariableName: $0.environmentVariableName
        )
      },
      acceptedAt: acceptedAt
    )
    _ = try EndpointSecretProtocolV1.decodeReceipt(JSONEncoder().encode(receipt))
    self.init(
      environment: environment,
      redactionValues: delivery.bindings.map(\.wrappedValue),
      receipt: receipt
    )
  }

  /// Carries authority and the exact mirror scope to the process boundary.
  /// A secret naming a coordinate is refused rather than silently overridden.
  package func addingMirrorAdmission(
    _ admission: HomebrewVerifiedMirrorAdmission?
  ) throws -> HomebrewEndpointSecretContext {
    guard let admission else { return self }
    let coordinates = admission.boundary.admissionEnvironment
    guard Set(coordinates.keys).isDisjoint(with: environment.keys) else {
      throw HomebrewEndpointSecretContextError.invalidDelivery
    }
    return HomebrewEndpointSecretContext(
      environment: environment.merging(coordinates) { current, _ in current },
      redactionValues: redactionValues,
      receipt: receipt,
      mirrorAdmission: admission
    )
  }

  package var description: String { "HomebrewEndpointSecretContext(<redacted>)" }
  package var debugDescription: String { description }
  package var customMirror: Mirror {
    Mirror(self, children: ["value": "<redacted>"], displayStyle: .struct)
  }
}

package enum HomebrewEndpointSecretContextError: Error, Equatable, Sendable {
  case invalidDelivery
}

// The gateway deliberately retains only closed classifications. Raw Homebrew
// bytes are examined in the caller's transient, limits-derived buffer and are
// never converted to Data or String here.
package struct HomebrewOperationOutputCapture: Equatable, Sendable {
  package let summary: OperationOutputSummaryV1
  package let truncated: Bool
  package let succeeded: Bool
  let mirrorRefusal: HomebrewMirrorLaunchRefusal?
  enum PolicyRefusal: Equatable, Sendable { case memberDenied, stale }
  private(set) var policyRefusal: PolicyRefusal?

  init(policyRefusal: PolicyRefusal) {
    self.init(
      summary: OperationOutputSummaryV1(stdoutCategories: [], stderrCategories: [], termination: "io-failed"),
      truncated: false, succeeded: false
    )
    self.policyRefusal = policyRefusal
  }

  package init(summary: OperationOutputSummaryV1, truncated: Bool, succeeded: Bool) {
    self.summary = summary
    self.truncated = truncated
    self.succeeded = succeeded
    self.mirrorRefusal = nil
  }

  init(mirrorRefusal: HomebrewMirrorLaunchRefusal) {
    self.summary = OperationOutputSummaryV1(stdoutCategories: [], stderrCategories: [], termination: "io-failed")
    self.truncated = false
    self.succeeded = false
    self.mirrorRefusal = mirrorRefusal
  }
}

/// Streaming exact-value redaction. Only the longest possible secret prefix is
/// retained between reads, and callers feed emitted bytes to the classification
/// gateway immediately. Raw pre-redaction bytes never enter a capture object.
struct HomebrewStreamingExactValueRedactor: Sendable {
  private static let replacement = Array("[REDACTED]".utf8)
  private let values: [[UInt8]]
  private var pending: [UInt8] = []

  init(values: [String]) {
    self.values = Array(Set(values.filter { !$0.isEmpty }.map { Array($0.utf8) }))
      .sorted { $0.count > $1.count }
  }

  mutating func consume(
    _ bytes: UnsafeRawBufferPointer,
    emit: (UnsafeRawBufferPointer) -> Void
  ) {
    guard let base = bytes.baseAddress else { return }
    let source = base.assumingMemoryBound(to: UInt8.self)
    for offset in 0..<bytes.count {
      pending.append(source[offset])
      drain(final: false, emit: emit)
    }
  }

  mutating func finish(emit: (UnsafeRawBufferPointer) -> Void) {
    drain(final: true, emit: emit)
  }

  private mutating func drain(
    final: Bool,
    emit: (UnsafeRawBufferPointer) -> Void
  ) {
    while !pending.isEmpty {
      let possible = values.filter { $0.starts(with: pending) }
      if !possible.isEmpty && !final { return }

      if let match = values.first(where: { pending.starts(with: $0) }) {
        Self.replacement.withUnsafeBytes(emit)
        pending.removeFirst(match.count)
        continue
      }
      if !possible.isEmpty, final, let exact = possible.first(where: { $0 == pending }) {
        Self.replacement.withUnsafeBytes(emit)
        pending.removeFirst(exact.count)
        continue
      }

      var byte = pending.removeFirst()
      withUnsafeBytes(of: &byte, emit)
    }
  }
}

package protocol HomebrewFixedOperationOutputCapturing: HomebrewFixedOperationExecuting {
  func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1
  ) async -> HomebrewOperationOutputCapture
  func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1,
    secretContext: HomebrewEndpointSecretContext
  ) async -> HomebrewOperationOutputCapture
  func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1,
    caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?,
    secretContext: HomebrewEndpointSecretContext
  ) async -> HomebrewOperationOutputCapture
}

extension HomebrewFixedOperationOutputCapturing {
  package func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1,
    caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?,
    secretContext: HomebrewEndpointSecretContext
  ) async -> HomebrewOperationOutputCapture {
    guard caskUpgradePolicy == nil else {
      return HomebrewOperationOutputCapture(
        summary: OperationOutputSummaryV1(
          stdoutCategories: [], stderrCategories: [], termination: "io-failed"
        ),
        truncated: false,
        succeeded: false
      )
    }
    guard !(operation == .upgrade && target.kind == .cask) else {
      return HomebrewOperationOutputCapture(
        summary: OperationOutputSummaryV1(
          stdoutCategories: [], stderrCategories: [], termination: "io-failed"
        ),
        truncated: false,
        succeeded: false
      )
    }
    return await executeCapturing(
      operation: operation,
      target: target,
      secretContext: secretContext
    )
  }

  package func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1,
    secretContext _: HomebrewEndpointSecretContext
  ) async -> HomebrewOperationOutputCapture {
    await executeCapturing(operation: operation, target: target)
  }
}

enum HomebrewProcessTermination: String, Sendable {
  case succeeded
  case exitedNonZero = "exited-nonzero"
  case terminated
  case timedOut = "timed-out"
  case cancelled
  case ioFailed = "io-failed"
}

struct HomebrewOperationOutputGateway: Sendable {
  private static let missingBottle = "failure-missing-bottle"
  private var stdout = HomebrewOutputCategorySet()
  private var stderr = HomebrewOutputCategorySet()
  private var rawBytes: UInt64 = 0
  private var isTruncated = false

  mutating func consume(_ bytes: UnsafeRawBufferPointer, stream: HomebrewOutputStream) {
    let count = UInt64(bytes.count)
    let remaining =
      OperationOutputLimitsV1.totalBytes > rawBytes
      ? OperationOutputLimitsV1.totalBytes - rawBytes
      : 0
    let accepted = min(count, remaining)
    if accepted < count { isTruncated = true }
    rawBytes += accepted
    guard accepted > 0, let base = bytes.baseAddress else { return }
    switch stream {
    case .stdout:
      stdout.consume(base, count: Int(accepted))
    case .stderr:
      stderr.consume(base, count: Int(accepted))
    }
  }

  func finish(
    termination: HomebrewProcessTermination, server: ServerOutputCategories = .shared
  ) -> HomebrewOperationOutputCapture {
    var errors = stderr.values
    if stderr.sawMissingBottle, server.names(Self.missingBottle) {
      // The named failure replaces the unclassified one its "Error:" set.
      errors = errors.filter { $0 != "failure-generic" && $0 != Self.missingBottle }
      errors = (errors + [Self.missingBottle]).sorted()
    }
    return HomebrewOperationOutputCapture(
      summary: OperationOutputSummaryV1(
        stdoutCategories: stdout.values,
        stderrCategories: errors,
        termination: termination.rawValue
      ),
      truncated: isTruncated,
      succeeded: termination == .succeeded
    )
  }
}

// Match state is an index into source-controlled byte literals. It is not a
// retained child-output fragment, so matches can span reads without retaining
// raw bytes.
private struct HomebrewOutputCategorySet: Sendable {
  // The two halves of Homebrew's refusal of `--force-bottle`, around the
  // formula's name. Both are needed: nothing else is called a missing bottle.
  private static let refusedForceBottle = "refused-force-bottle"
  private static let hasNoBottle = "has-no-bottle"
  private static let markers: Set<String> = [refusedForceBottle, hasNoBottle]

  private static let patterns: [(String, [UInt8])] = [
    (refusedForceBottle, Array("--force-bottle` passed but".utf8)),
    (hasNoBottle, Array("has no bottle".utf8)),
    ("failure-already-installed", Array("already installed".utf8)),
    ("failure-not-installed", Array("not installed".utf8)),
    ("failure-package-unavailable", Array("not found".utf8)),
    ("failure-package-unavailable", Array("no available formula".utf8)),
    ("failure-dependency", Array("dependenc".utf8)),
    ("failure-checksum", Array("checksum".utf8)),
    ("failure-permission", Array("permission".utf8)),
    ("failure-network", Array("network".utf8)),
    ("failure-download", Array("download failed".utf8)),
    ("failure-generic", Array("error".utf8)),
    ("warning", Array("warning".utf8)),
    ("progress-download", Array("download".utf8)),
    ("progress-install", Array("install".utf8)),
    ("progress-upgrade", Array("upgrade".utf8)),
    ("progress-uninstall", Array("uninstall".utf8)),
    ("progress-pour", Array("pour".utf8)),
    ("progress-link", Array("link".utf8)),
    ("progress-cleanup", Array("cleanup".utf8)),
  ]

  private var states: [Int]
  private var categories = Set<String>()
  private var sawBytes = false

  init() {
    states = Array(repeating: 0, count: Self.patterns.count)
  }

  mutating func consume(_ base: UnsafeRawPointer, count: Int) {
    guard count > 0 else { return }
    sawBytes = true
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    for offset in 0..<count {
      let byte = asciiLowercase(bytes[offset])
      for index in Self.patterns.indices {
        let pattern = Self.patterns[index].1
        var state = states[index]
        while state > 0 && byte != pattern[state] {
          state = 0
        }
        if byte == pattern[state] { state += 1 }
        if state == pattern.count {
          categories.insert(Self.patterns[index].0)
          state = 0
        }
        states[index] = state
      }
    }
  }

  var sawMissingBottle: Bool { Self.markers.isSubset(of: categories) }

  var values: [String] {
    let found = categories.subtracting(Self.markers)
    if found.isEmpty, sawBytes { return ["unrecognised"] }
    return found.sorted()
  }

  private func asciiLowercase(_ byte: UInt8) -> UInt8 {
    (65...90).contains(byte) ? byte + 32 : byte
  }
}
