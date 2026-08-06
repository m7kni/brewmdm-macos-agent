import BrewMDMProtocol
import Foundation

// The gateway deliberately retains only closed classifications. Raw Homebrew
// bytes are examined in the caller's transient, limits-derived buffer and are
// never converted to Data or String here.
package struct HomebrewOperationOutputCapture: Equatable, Sendable {
  package let summary: OperationOutputSummaryV1
  package let truncated: Bool
  package let succeeded: Bool

  package init(summary: OperationOutputSummaryV1, truncated: Bool, succeeded: Bool) {
    self.summary = summary
    self.truncated = truncated
    self.succeeded = succeeded
  }
}

package protocol HomebrewFixedOperationOutputCapturing: HomebrewFixedOperationExecuting {
  func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1
  ) async -> HomebrewOperationOutputCapture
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

  func finish(termination: HomebrewProcessTermination) -> HomebrewOperationOutputCapture {
    HomebrewOperationOutputCapture(
      summary: OperationOutputSummaryV1(
        stdoutCategories: stdout.values,
        stderrCategories: stderr.values,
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
  private static let patterns: [(String, [UInt8])] = [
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

  var values: [String] {
    if categories.isEmpty, sawBytes { return ["unrecognised"] }
    return categories.sorted()
  }

  private func asciiLowercase(_ byte: UInt8) -> UInt8 {
    (65...90).contains(byte) ? byte + 32 : byte
  }
}
