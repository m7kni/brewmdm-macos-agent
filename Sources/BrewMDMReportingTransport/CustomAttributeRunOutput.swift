import BrewMDMInventoryCollector
import BrewMDMManagedScript
import BrewMDMProtocol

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
    return CustomAttributeOutputParser.parse(standardOutput, as: valueType)
  }
}
