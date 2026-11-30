import BrewMDMProtocol
import Foundation

/// What one run of an attribute script produced. It is inert: it holds no
/// script, interpreter, path or command, and nothing here starts a process.
public struct CustomAttributeRunOutput: Equatable, Sendable {
  /// The result type the script was published with.
  public let valueType: CustomAttributeValueTypeV1
  /// Nil when the script did not exit by itself: it was refused, timed out,
  /// was cancelled or was ended by a signal.
  public let exitStatus: Int32?
  public let standardOutput: String
  public let truncated: Bool

  public init(valueType: CustomAttributeValueTypeV1, exitStatus: Int32?, standardOutput: String, truncated: Bool) {
    self.valueType = valueType
    self.exitStatus = exitStatus
    self.standardOutput = standardOutput
    self.truncated = truncated
  }

  /// The value of a delivered definition. Only a complete, successful run whose
  /// whole output parses as the one agreed type has a value. Everything else is
  /// null: never an empty string, a default, or a shortened or rounded value.
  func value(for definition: CustomAttributeDefinitionV1) -> CustomAttributeJSONValueV1 {
    guard exitStatus == 0, !truncated, valueType == definition.valueType else { return .null }
    let text = standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.utf8.count <= Int(CustomAttributesLimitsV1.stringValueUtf8Bytes) else { return .null }
    switch valueType {
    case .string: return Self.isPrintable(text) ? .string(text) : .null
    case .integer: return Self.integer(text).map(CustomAttributeJSONValueV1.integer) ?? .null
    case .boolean: return Self.boolean(text).map(CustomAttributeJSONValueV1.boolean) ?? .null
    case .dateTime: return Self.dateTime(text).map(CustomAttributeJSONValueV1.string) ?? .null
    }
  }

  /// No control character except tab and line feed: the server stores JSON
  /// text, which cannot hold a NUL. No U+FFFD either: it stands for bytes that
  /// were not UTF-8, so the real output is unknown.
  private static func isPrintable(_ text: String) -> Bool {
    text.unicodeScalars.allSatisfy { scalar in
      switch scalar.value {
      case 0x09, 0x0A: true
      case 0x00...0x1F, 0x7F...0x9F, 0xFFFD: false
      default: true
      }
    }
  }

  /// One plain decimal number. A sign prefix, leading zero, fraction or unit
  /// is refused, not interpreted.
  private static func integer(_ text: String) -> Int64? {
    let limit = Int64(CustomAttributesLimitsV1.maximumIntegerMagnitude)
    guard let number = Int64(text), String(number) == text, (-limit...limit).contains(number) else { return nil }
    return number
  }

  /// Python prints `True`, shells print `true`. Nothing else is a boolean.
  private static func boolean(_ text: String) -> Bool? {
    switch text.lowercased() {
    case "true": true
    case "false": false
    default: nil
    }
  }

  /// A whole-second RFC 3339 time with an explicit offset, reported in UTC. The
  /// agent and the server must read the same instant from it, so a date that a
  /// formatter would roll over or cannot write back is refused. So is any date
  /// before 1583, where the two sides' calendars may differ.
  private static func dateTime(_ text: String) -> String? {
    guard isWholeSecondTime(text), let offset = offsetSeconds(text) else { return nil }
    let formatter = ISO8601DateFormatter()
    guard let date = formatter.date(from: text), let zone = TimeZone(secondsFromGMT: offset) else { return nil }
    let canonical = formatter.string(from: date)
    guard isWholeSecondTime(canonical), canonical.prefix(4) >= "1583", formatter.date(from: canonical) == date else {
      return nil
    }
    formatter.timeZone = zone
    guard formatter.string(from: date).prefix(19) == text.prefix(19) else { return nil }
    return canonical
  }

  private static func isWholeSecondTime(_ text: String) -> Bool {
    let pattern = "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})$"
    return text.range(of: pattern, options: .regularExpression) != nil
  }

  private static func offsetSeconds(_ text: String) -> Int? {
    if text.hasSuffix("Z") { return 0 }
    let suffix = text.suffix(6)
    guard let hours = Int(suffix.dropFirst().prefix(2)), let minutes = Int(suffix.suffix(2)),
      hours < 24, minutes < 60
    else { return nil }
    return (suffix.hasPrefix("-") ? -1 : 1) * (hours * 3600 + minutes * 60)
  }
}
