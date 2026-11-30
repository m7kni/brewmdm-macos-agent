import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

/// Definitions are opaque presentation metadata. Values are deliberately inert: a name is
/// never evaluated, and a delivered definition with no usable output is reported as null.
/// Output for a definition that was not delivered is dropped. When the values together
/// exceed the report bound, the longest are reported as null until the rest fit.
public enum CustomAttributeDataOnlyValues {
  /// Reports an unknown value for every definition when no run output is available.
  public static func collect(
    _ definitions: CustomAttributeDefinitionsV1,
    collectedAt: String
  ) throws -> CustomAttributeValuesV1 {
    try collectFromOutputs(definitions, outputs: [:], collectedAt: collectedAt)
  }

  /// Reports usable output for delivered definitions, or an unknown value otherwise.
  public static func collectFromOutputs(
    _ definitions: CustomAttributeDefinitionsV1,
    outputs: [String: CustomAttributeRunOutput],
    collectedAt: String
  ) throws -> CustomAttributeValuesV1 {
    var values: [CustomAttributeJSONValueV1] = definitions.definitions.map { definition in
      outputs[definition.definitionId]?.value(for: definition) ?? .null
    }
    var data = try encoded(definitions, values, collectedAt: collectedAt)
    while data.count > Int(CustomAttributesLimitsV1.outerIngressBytes), let longest = longestText(values) {
      values[longest] = .null
      data = try encoded(definitions, values, collectedAt: collectedAt)
    }
    let report = try CustomAttributesProtocolV1.decodeValues(data)
    return report
  }

  private static func encoded(
    _ definitions: CustomAttributeDefinitionsV1, _ values: [CustomAttributeJSONValueV1], collectedAt: String
  ) throws -> Data {
    let records: [[String: Any]] = zip(definitions.definitions, values).map { definition, value in
      ["definitionId": definition.definitionId, "valueType": definition.valueType.rawValue, "value": jsonObject(value)]
    }
    let object: [String: Any] = ["hashRevision": "brewmdm.custom-attribute-values/v1", "collectedAt": collectedAt, "values": records]
    return try JSONSerialization.data(withJSONObject: object)
  }

  private static func longestText(_ values: [CustomAttributeJSONValueV1]) -> Int? {
    values.indices.filter { textBytes(values[$0]) > 0 }.max { textBytes(values[$0]) < textBytes(values[$1]) }
  }

  private static func textBytes(_ value: CustomAttributeJSONValueV1) -> Int {
    guard case .string(let text) = value else { return 0 }
    return text.utf8.count
  }

  private static func jsonObject(_ value: CustomAttributeJSONValueV1) -> Any {
    switch value {
    case .string(let text): text
    case .integer(let number): NSNumber(value: number)
    case .boolean(let flag): NSNumber(value: flag)
    case .null: NSNull()
    }
  }
}

public struct CustomAttributeReportClient: Sendable {
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport
  private let now: @Sendable () -> String
  private let outputs: @Sendable () async -> [String: CustomAttributeRunOutput]

  /// Creates a reporter without run output, as used by the daemon today.
  public init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport,
    now: @escaping @Sendable () -> String
  ) {
    self.init(sessionAcquirer: sessionAcquirer, transport: transport, now: now, outputs: { [:] })
  }

  /// Creates a reporter that reads the newest run output by definition id.
  public static func withOutputs(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport,
    now: @escaping @Sendable () -> String,
    outputs: @escaping @Sendable () async -> [String: CustomAttributeRunOutput]
  ) -> Self {
    Self(sessionAcquirer: sessionAcquirer, transport: transport, now: now, outputs: outputs)
  }

  private init(
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport,
    now: @escaping @Sendable () -> String,
    outputs: @escaping @Sendable () async -> [String: CustomAttributeRunOutput]
  ) {
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
    self.now = now
    self.outputs = outputs
  }

  public func report() async throws {
    let credential = try await sessionAcquirer.acquireSession()
    let definitionsResponse = try await transport.customAttributeDefinitions(credential: credential)
    guard definitionsResponse.statusCode == 200 else { return }
    let definitions = try CustomAttributesProtocolV1.decodeDefinitions(definitionsResponse.body)
    let values = try CustomAttributeDataOnlyValues.collectFromOutputs(definitions, outputs: await outputs(), collectedAt: now())
    let response = try await transport.customAttributeValues(body: try JSONEncoder().encode(values), credential: credential)
    guard response.statusCode == 200 else { throw AgentHTTPTransportError.invalidResponse }
  }
}
