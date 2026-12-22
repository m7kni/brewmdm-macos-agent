import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

public struct HomebrewContainmentReportReceipt: Equatable, Sendable {
  public let executionID: String
  public let acceptedAt: String
  public let complianceStatus: HomebrewContainmentComplianceStatus
  public let outcome: HomebrewContainmentOutcomeV1?
}

public enum HomebrewContainmentComplianceStatus: Equatable, Sendable {
  case compliant
  case nonCompliant
}

public enum HomebrewContainmentReportStatus: Equatable, Sendable {
  case committed
  case replayed
}

public struct HomebrewContainmentReportResult: Equatable, Sendable {
  public let status: HomebrewContainmentReportStatus
  public let receipt: HomebrewContainmentReportReceipt
}

public enum HomebrewContainmentReportError: Error, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  case invalidReport
  case requestTooLarge
  case terminal
  case unavailable
  case cancelled

  public var description: String {
    switch self {
    case .invalidReport: "invalid-report"
    case .requestTooLarge: "request-too-large"
    case .terminal: "terminal"
    case .unavailable: "unavailable"
    case .cancelled: "cancelled"
    }
  }

  public var debugDescription: String { description }
}

public struct HomebrewContainmentReportClient: Sendable {
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport
  private let retryPolicy: ReportingRetryPolicy
  private let sleep: @Sendable (TimeInterval) async throws -> Void

  public init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport,
    retryPolicy: ReportingRetryPolicy = .init(),
    sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { delay in
      try await Task.sleep(for: .seconds(delay))
    }
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.retryPolicy = retryPolicy
    self.sleep = sleep
  }

  public func report(
    _ report: HomebrewContainmentReportV1
  ) async throws -> HomebrewContainmentReportResult {
    let bytes = try retainedReportBytes(report)
    var uploadAttempts = 0
    var sawUnauthorized = false

    for acquisitionCycle in 1 ... 3 {
      if Task.isCancelled { throw HomebrewContainmentReportError.cancelled }
      let credential: DeviceSessionCredential
      do {
        credential = try await sessionAcquirer.acquireSession()
      } catch let error as DeviceSessionAcquisitionError {
        switch error {
        case .retryable(let retryAfter):
          guard acquisitionCycle < 3 else {
            throw HomebrewContainmentReportError.unavailable
          }
          try await sleepBeforeSessionRetry(
            ordinal: acquisitionCycle,
            retryAfter: retryAfter
          )
          continue
        case .terminal:
          throw HomebrewContainmentReportError.terminal
        case .cancelled:
          throw HomebrewContainmentReportError.cancelled
        }
      } catch is CancellationError {
        throw HomebrewContainmentReportError.cancelled
      } catch {
        if Task.isCancelled { throw HomebrewContainmentReportError.cancelled }
        throw HomebrewContainmentReportError.terminal
      }

      while uploadAttempts < 5 {
        if Task.isCancelled { throw HomebrewContainmentReportError.cancelled }
        uploadAttempts += 1
        do {
          let response = try await transport.containment(body: bytes, credential: credential)
          switch response.statusCode {
          case 200:
            return try Self.decodeResult(response.body, for: report.executionId)
          case 401:
            await sessionAcquirer.invalidateSession(
              rejectedCredential: credential
            )
            guard !sawUnauthorized, acquisitionCycle < 3 else {
              throw HomebrewContainmentReportError.terminal
            }
            sawUnauthorized = true
            break
          case _ where response.isTemporarilyUnavailable && uploadAttempts < 5:
            try await sleepBeforeRetry(
              ordinal: uploadAttempts,
              retryAfter: response.retryAfter
            )
            continue
          case _ where response.isTemporarilyUnavailable:
            throw HomebrewContainmentReportError.unavailable
          default:
            throw HomebrewContainmentReportError.terminal
          }
        } catch let error as AgentHTTPTransportError
          where error == .transportFailed && uploadAttempts < 5
        {
          try await sleepBeforeRetry(ordinal: uploadAttempts, retryAfter: nil)
          continue
        } catch let error as AgentHTTPTransportError {
          if error == .cancelled {
            throw HomebrewContainmentReportError.cancelled
          }
          if error == .transportFailed {
            throw HomebrewContainmentReportError.unavailable
          }
          throw HomebrewContainmentReportError.terminal
        } catch is CancellationError {
          throw HomebrewContainmentReportError.cancelled
        } catch let error as HomebrewContainmentReportError {
          throw error
        } catch {
          if Task.isCancelled { throw HomebrewContainmentReportError.cancelled }
          throw HomebrewContainmentReportError.unavailable
        }
        break
      }
      if uploadAttempts == 5 { throw HomebrewContainmentReportError.unavailable }
    }
    throw HomebrewContainmentReportError.terminal
  }

  private func retainedReportBytes(_ report: HomebrewContainmentReportV1) throws -> Data {
    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let bytes = try encoder.encode(report)
      guard bytes.count <= Int(HomebrewContainmentReportV1Limits.ingressBytes) else {
        throw HomebrewContainmentReportError.requestTooLarge
      }
      guard try decodeHomebrewContainmentReportV1(bytes) == report else {
        throw HomebrewContainmentReportError.invalidReport
      }
      return bytes
    } catch let error as HomebrewContainmentReportError {
      throw error
    } catch {
      throw HomebrewContainmentReportError.invalidReport
    }
  }

  private func sleepBeforeRetry(ordinal: Int, retryAfter: String?) async throws {
    do {
      try await sleep(retryPolicy.delay(forRetryOrdinal: ordinal, retryAfter: retryAfter))
    } catch is CancellationError {
      throw HomebrewContainmentReportError.cancelled
    } catch {
      if Task.isCancelled { throw HomebrewContainmentReportError.cancelled }
      throw HomebrewContainmentReportError.unavailable
    }
  }

  private func sleepBeforeSessionRetry(
    ordinal: Int,
    retryAfter: DeviceSessionRetryAfter?
  ) async throws {
    do {
      try await sleep(retryPolicy.delay(
        forRetryOrdinal: ordinal,
        deviceSessionRetryAfter: retryAfter
      ))
    } catch is CancellationError {
      throw HomebrewContainmentReportError.cancelled
    } catch {
      if Task.isCancelled { throw HomebrewContainmentReportError.cancelled }
      throw HomebrewContainmentReportError.unavailable
    }
  }

  private static func decodeResult(
    _ data: Data,
    for executionID: String
  ) throws -> HomebrewContainmentReportResult {
    do {
      guard data.count <= Int(HomebrewContainmentReportV1Limits.ingressBytes) else {
        throw HomebrewContainmentReportError.terminal
      }
      try ContainmentReceiptJSON.validate(data)
      guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        Set(object.keys) == ["status", "receipt"],
        let statusValue = object["status"] as? String,
        let receipt = object["receipt"] as? [String: Any],
        Set(receipt.keys).isSubset(of: ["executionId", "acceptedAt", "complianceStatus", "outcome"]),
        let receivedExecutionID = receipt["executionId"] as? String,
        receivedExecutionID == executionID,
        isCanonicalUUID(receivedExecutionID),
        let acceptedAt = receipt["acceptedAt"] as? String,
        isCanonicalTimestamp(acceptedAt),
        let complianceStatusValue = receipt["complianceStatus"] as? String,
        let outcomeValue = receipt["outcome"] as? String?
      else {
        throw HomebrewContainmentReportError.terminal
      }
      let outcome = outcomeValue.flatMap { HomebrewContainmentOutcomeV1(rawValue: $0) }
      guard outcomeValue == nil || outcome != nil else {
        throw HomebrewContainmentReportError.terminal
      }

      let status: HomebrewContainmentReportStatus
      switch statusValue {
      case "committed": status = .committed
      case "replayed": status = .replayed
      default: throw HomebrewContainmentReportError.terminal
      }
      let complianceStatus: HomebrewContainmentComplianceStatus
      switch complianceStatusValue {
      case "compliant": complianceStatus = .compliant
      case "non-compliant": complianceStatus = .nonCompliant
      default: throw HomebrewContainmentReportError.terminal
      }
      return HomebrewContainmentReportResult(
        status: status,
        receipt: HomebrewContainmentReportReceipt(
          executionID: receivedExecutionID,
          acceptedAt: acceptedAt,
          complianceStatus: complianceStatus,
          outcome: outcome
        )
      )
    } catch let error as HomebrewContainmentReportError {
      throw error
    } catch {
      throw HomebrewContainmentReportError.terminal
    }
  }

  private static func isCanonicalUUID(_ value: String) -> Bool {
    guard let uuid = UUID(uuidString: value) else { return false }
    return uuid.uuidString.lowercased() == value
  }

  private static func isCanonicalTimestamp(_ value: String) -> Bool {
    guard value.range(
      of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$"#,
      options: .regularExpression
    ) != nil
    else {
      return false
    }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = value.contains(".")
      ? [.withInternetDateTime, .withFractionalSeconds]
      : [.withInternetDateTime]
    return formatter.date(from: value) != nil
  }
}

private struct ContainmentReceiptJSON {
  private let source: String
  private var index: String.Index
  private var nodes: UInt64 = 0

  private init(source: String) {
    self.source = source
    index = source.startIndex
  }

  static func validate(_ data: Data) throws {
    guard let source = String(data: data, encoding: .utf8), !source.hasPrefix("\u{feff}") else {
      throw HomebrewContainmentReportError.terminal
    }
    var parser = Self(source: source)
    try parser.skipWhitespace()
    try parser.parseValue(containerDepth: 0)
    try parser.skipWhitespace()
    guard parser.index == source.endIndex else { throw HomebrewContainmentReportError.terminal }
  }

  private mutating func skipWhitespace() throws {
    while index < source.endIndex, source[index].isWhitespace {
      index = source.index(after: index)
    }
  }

  private mutating func parseValue(containerDepth: UInt64) throws {
    nodes += 1
    guard nodes <= HomebrewContainmentReportV1Limits.aggregateJsonNodes else {
      throw HomebrewContainmentReportError.terminal
    }
    guard index < source.endIndex else { throw HomebrewContainmentReportError.terminal }
    switch source[index] {
    case "{": try parseObject(parentDepth: containerDepth)
    case "[": try parseArray(parentDepth: containerDepth)
    case "\"": _ = try parseString()
    default:
      while index < source.endIndex,
        !source[index].isWhitespace,
        ![",", "]", "}"].contains(source[index])
      {
        index = source.index(after: index)
      }
    }
  }

  private mutating func parseObject(parentDepth: UInt64) throws {
    let depth = parentDepth + 1
    guard depth <= HomebrewContainmentReportV1Limits.nestingDepth else {
      throw HomebrewContainmentReportError.terminal
    }
    index = source.index(after: index)
    try skipWhitespace()
    var keys = Set<String>()
    if index < source.endIndex, source[index] == "}" {
      index = source.index(after: index)
      return
    }
    while true {
      let key = try parseString()
      guard keys.insert(key).inserted else { throw HomebrewContainmentReportError.terminal }
      try skipWhitespace()
      guard index < source.endIndex, source[index] == ":" else {
        throw HomebrewContainmentReportError.terminal
      }
      index = source.index(after: index)
      try skipWhitespace()
      try parseValue(containerDepth: depth)
      try skipWhitespace()
      guard index < source.endIndex else { throw HomebrewContainmentReportError.terminal }
      if source[index] == "}" {
        index = source.index(after: index)
        return
      }
      guard source[index] == "," else { throw HomebrewContainmentReportError.terminal }
      index = source.index(after: index)
      try skipWhitespace()
    }
  }

  private mutating func parseArray(parentDepth: UInt64) throws {
    let depth = parentDepth + 1
    guard depth <= HomebrewContainmentReportV1Limits.nestingDepth else {
      throw HomebrewContainmentReportError.terminal
    }
    index = source.index(after: index)
    try skipWhitespace()
    if index < source.endIndex, source[index] == "]" {
      index = source.index(after: index)
      return
    }
    while true {
      try parseValue(containerDepth: depth)
      try skipWhitespace()
      guard index < source.endIndex else { throw HomebrewContainmentReportError.terminal }
      if source[index] == "]" {
        index = source.index(after: index)
        return
      }
      guard source[index] == "," else { throw HomebrewContainmentReportError.terminal }
      index = source.index(after: index)
      try skipWhitespace()
    }
  }

  private mutating func parseString() throws -> String {
    guard index < source.endIndex, source[index] == "\"" else {
      throw HomebrewContainmentReportError.terminal
    }
    let start = index
    index = source.index(after: index)
    var escaped = false
    while index < source.endIndex {
      let character = source[index]
      index = source.index(after: index)
      if escaped {
        escaped = false
      } else if character == "\\" {
        escaped = true
      } else if character == "\"" {
        guard let decoded = try? JSONSerialization.jsonObject(
          with: Data(source[start..<index].utf8),
          options: [.fragmentsAllowed]
        ) as? String else {
          throw HomebrewContainmentReportError.terminal
        }
        return decoded
      }
    }
    throw HomebrewContainmentReportError.terminal
  }
}
