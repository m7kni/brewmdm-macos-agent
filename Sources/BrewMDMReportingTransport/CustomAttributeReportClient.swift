import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

/// Definitions are opaque presentation metadata. Values are deliberately inert: this
/// endpoint reports null for every delivered definition and never evaluates its name.
public enum CustomAttributeDataOnlyValues {
  public static func collect(_ definitions: CustomAttributeDefinitionsV1, collectedAt: String) throws -> CustomAttributeValuesV1 {
    let values: [[String: Any]] = definitions.definitions.map { ["definitionId": $0.definitionId, "valueType": $0.valueType.rawValue, "value": NSNull()] }
    let object: [String: Any] = ["hashRevision": "brewmdm.custom-attribute-values/v1", "collectedAt": collectedAt, "values": values]
    let data = try JSONSerialization.data(withJSONObject: object)
    let report = try CustomAttributesProtocolV1.decodeValues(data)
    return report
  }
}

public struct CustomAttributeReportClient: Sendable {
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport
  private let now: @Sendable () -> String
  public init(sessionAcquirer: any DeviceSessionAcquiring, transport: any AgentHTTPTransport, now: @escaping @Sendable () -> String) { self.sessionAcquirer = sessionAcquirer; self.transport = transport; self.now = now }
  public func report() async throws {
    let credential = try await sessionAcquirer.acquireSession()
    let definitionsResponse = try await transport.customAttributeDefinitions(credential: credential)
    guard definitionsResponse.statusCode == 200 else { return }
    let definitions = try CustomAttributesProtocolV1.decodeDefinitions(definitionsResponse.body)
    let values = try CustomAttributeDataOnlyValues.collect(definitions, collectedAt: now())
    let response = try await transport.customAttributeValues(body: try JSONEncoder().encode(values), credential: credential)
    guard response.statusCode == 200 else { throw AgentHTTPTransportError.invalidResponse }
  }
}
