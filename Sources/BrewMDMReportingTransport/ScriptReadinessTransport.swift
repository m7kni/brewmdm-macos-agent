import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Synchronization

/// A snapshot from the verified enrolment binding. The caller still owns the live binding CAS.
package struct ScriptReadinessBinding: Equatable, Sendable {
  package let origin: String
  package let instanceID: String
  package let deviceID: String
  package let generation: String

  package init(origin: String, instanceID: String, deviceID: String, generation: String) throws {
    guard EffectivePolicyProtocolV2.isCanonicalHTTPSOrigin(origin) else {
      throw AgentHTTPTransportError.invalidOrigin
    }
    guard [instanceID, deviceID, generation].allSatisfy(ScriptReadinessWire.isCanonicalID) else {
      throw AgentHTTPTransportError.invalidRequest
    }
    self.origin = origin
    self.instanceID = instanceID
    self.deviceID = deviceID
    self.generation = generation
  }
}

package enum ScriptReadinessState: String, Equatable, Sendable {
  case pending, eligible, refused, unknown
}

package enum ScriptReadinessRefusal: String, Equatable, Sendable {
  case historyMissing = "history-missing"
  case historyInvalid = "history-invalid"
  case storageUnavailable = "storage-unavailable"
}

/// Eligibility is not proof of local history. Match the publication against the ledger before use.
package struct ScriptReadinessDisposition: Equatable, Sendable, CustomReflectable {
  package let state: ScriptReadinessState
  package let reason: ScriptReadinessRefusal?
  package let publicationID: String?

  package var customMirror: Mirror {
    Mirror(self, children: ["state": state.rawValue], displayStyle: .struct)
  }
}

/// An in-flight inspection, not a cacheable readiness decision. Its fence can be sent once.
package final class ScriptReadinessInspection: Sendable, CustomReflectable {
  package let disposition: ScriptReadinessDisposition
  private let binding: ScriptReadinessBinding
  private let credential: DeviceSessionCredential
  private let inspectionID: Mutex<String?>

  fileprivate init(
    disposition: ScriptReadinessDisposition,
    binding: ScriptReadinessBinding,
    credential: DeviceSessionCredential,
    inspectionID: String?
  ) {
    self.disposition = disposition
    self.binding = binding
    self.credential = credential
    self.inspectionID = Mutex(inspectionID)
  }

  package var customMirror: Mirror {
    Mirror(self, children: ["state": disposition.state.rawValue], displayStyle: .class)
  }

  fileprivate func takeFence(
    binding: ScriptReadinessBinding, credential: DeviceSessionCredential, publicationID: String
  ) throws -> String {
    guard self.binding == binding, self.credential === credential,
      ScriptReadinessWire.isCanonicalID(publicationID),
      disposition.publicationID.map({ $0 == publicationID }) ?? true
    else {
      throw AgentHTTPTransportError.invalidRequest
    }
    // Consume before I/O, including on an ambiguous reply. This lock never crosses an await.
    return try inspectionID.withLock { fence in
      guard let value = fence else { throw AgentHTTPTransportError.invalidRequest }
      fence = nil
      return value
    }
  }
}

/// The passive readiness exchange, bounded independently of the shared HTTP transport.
package struct ScriptReadinessTransport: Sendable {
  private let transport: URLSessionAgentHTTPTransport
  private let bodyLimit: Int

  package init(transport: URLSessionAgentHTTPTransport, resultIngressBytes: UInt64) {
    self.transport = transport
    // The closed readiness alternative is much smaller than a run result. Do not change the run budget.
    bodyLimit = Int(min(1_024, resultIngressBytes))
  }

  // The caller supplies the normal device session and calls with neither local lease held.
  // There is no automatic reauthentication, retry, or binding read here.
  package func inspectScriptReadiness(
    binding: ScriptReadinessBinding, credential: DeviceSessionCredential
  ) async throws -> ScriptReadinessInspection {
    let reply = try await reconcileScriptReadiness(.inspect, binding: binding, credential: credential)
    return ScriptReadinessInspection(
      disposition: reply.disposition, binding: binding, credential: credential, inspectionID: reply.inspectionID
    )
  }

  package func acknowledgeScriptReadiness(
    binding: ScriptReadinessBinding,
    inspection: ScriptReadinessInspection,
    publicationID: String,
    credential: DeviceSessionCredential
  ) async throws -> ScriptReadinessDisposition {
    let fence = try inspection.takeFence(binding: binding, credential: credential, publicationID: publicationID)
    let reply = try await reconcileScriptReadiness(
      .acknowledge(inspectionID: fence, publicationID: publicationID), binding: binding, credential: credential
    )
    return reply.disposition
  }

  package func refuseScriptReadiness(
    binding: ScriptReadinessBinding, reason: ScriptReadinessRefusal, credential: DeviceSessionCredential
  ) async throws -> ScriptReadinessDisposition {
    let reply = try await reconcileScriptReadiness(.refuse(reason), binding: binding, credential: credential)
    return reply.disposition
  }

  private func reconcileScriptReadiness(
    _ operation: ScriptReadinessOperation, binding: ScriptReadinessBinding, credential: DeviceSessionCredential
  ) async throws -> ScriptReadinessReply {
    let body = try ScriptReadinessWire.encode(operation, binding: binding)
    let response = try await transport.sendScriptReadiness(
      body: body, bodyLimit: bodyLimit, origin: binding.origin, credential: credential
    )
    guard !Task.isCancelled else { throw AgentHTTPTransportError.cancelled }
    return try ScriptReadinessWire.decode(response.body, bodyLimit: bodyLimit, binding: binding, operation: operation)
  }
}

private enum ScriptReadinessOperation {
  case inspect
  case acknowledge(inspectionID: String, publicationID: String)
  case refuse(ScriptReadinessRefusal)
}

private struct ScriptReadinessReply {
  let disposition: ScriptReadinessDisposition
  let inspectionID: String?
}

enum ScriptReadinessWire {
  private static let headerLimit = 8_192
  private static let requiredReplyFields: Set<String> = ["instanceId", "deviceId", "bindingGeneration", "state"]

  static func validateHeaders(_ response: HTTPURLResponse, expectedURL: URL, statuses: Set<Int> = [200]) throws {
    guard response.url?.absoluteString == expectedURL.absoluteString, statuses.contains(response.statusCode) else {
      throw AgentHTTPTransportError.invalidResponse
    }
    var remaining = headerLimit
    var contentTypes: [String] = []
    var cacheControls: [String] = []
    for (key, value) in response.allHeaderFields {
      guard let name = key as? String, let text = value as? String else {
        throw AgentHTTPTransportError.invalidResponse
      }
      remaining -= name.utf8.count + text.utf8.count + 4
      guard remaining >= 0 else { throw AgentHTTPTransportError.invalidResponse }
      switch name.lowercased() {
      case "content-type": contentTypes.append(text)
      case "cache-control": cacheControls.append(text)
      case "content-encoding", "trailer": throw AgentHTTPTransportError.invalidResponse
      default: break
      }
    }
    guard contentTypes == ["application/json"], cacheControls == ["no-store"] else {
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  static func isCanonicalID(_ value: String) -> Bool {
    value != "00000000-0000-0000-0000-000000000000" && UUID(uuidString: value)?.uuidString.lowercased() == value
  }

  fileprivate static func encode(_ operation: ScriptReadinessOperation, binding: ScriptReadinessBinding) throws -> Data {
    var fields = ["instanceId": binding.instanceID, "deviceId": binding.deviceID, "bindingGeneration": binding.generation]
    switch operation {
    case .inspect:
      fields["operation"] = "inspect"
    case .acknowledge(let inspectionID, let publicationID):
      fields["operation"] = "acknowledge"
      fields["inspectionId"] = inspectionID
      fields["publicationId"] = publicationID
    case .refuse(let reason):
      fields["operation"] = "refuse"
      fields["reason"] = reason.rawValue
    }
    do {
      return try JSONEncoder().encode(["scriptReadiness": fields])
    } catch {
      throw AgentHTTPTransportError.invalidRequest
    }
  }

  fileprivate static func decode(
    _ body: Data, bodyLimit: Int, binding: ScriptReadinessBinding, operation: ScriptReadinessOperation
  ) throws -> ScriptReadinessReply {
    guard body.count <= bodyLimit else { throw AgentHTTPTransportError.responseTooLarge }
    var parser = ScriptReadinessReplyJSON(bytes: Array(body))
    let fields = try parser.parse()
    guard fields["instanceId"] == binding.instanceID, fields["deviceId"] == binding.deviceID,
      fields["bindingGeneration"] == binding.generation,
      let state = fields["state"].flatMap(ScriptReadinessState.init(rawValue:))
    else { throw AgentHTTPTransportError.invalidResponse }
    let actionable = state == .pending || state == .eligible
    var allowedFields = requiredReplyFields
    let reason = fields["reason"].flatMap(ScriptReadinessRefusal.init(rawValue:))
    if validReason(reason, for: state) { allowedFields.insert("reason") }
    let publicationID = fields["publicationId"]
    if state == .eligible {
      guard let publicationID, isCanonicalID(publicationID) else { throw AgentHTTPTransportError.invalidResponse }
      allowedFields.insert("publicationId")
    }
    let inspectionID = fields["inspectionId"]
    switch operation {
    case .inspect where actionable:
      guard let inspectionID, isCanonicalID(inspectionID) else { throw AgentHTTPTransportError.invalidResponse }
      allowedFields.insert("inspectionId")
    case .acknowledge(_, let expectedPublication):
      let committed = state == .eligible && reason == nil && publicationID == expectedPublication
      let refusedPublication = state == .refused && reason == .historyInvalid
      guard committed || refusedPublication else { throw AgentHTTPTransportError.invalidResponse }
    case .refuse(let requestedReason) where actionable:
      guard requestedReason == .storageUnavailable, reason == .storageUnavailable else {
        throw AgentHTTPTransportError.invalidResponse
      }
    default:
      break
    }
    guard Set(fields.keys) == allowedFields, state != .refused || reason != nil else {
      throw AgentHTTPTransportError.invalidResponse
    }
    return ScriptReadinessReply(
      disposition: ScriptReadinessDisposition(state: state, reason: reason, publicationID: publicationID),
      inspectionID: inspectionID
    )
  }

  private static func validReason(_ reason: ScriptReadinessRefusal?, for state: ScriptReadinessState) -> Bool {
    switch state {
    case .pending, .eligible: reason == .storageUnavailable
    case .refused: reason == .historyMissing || reason == .historyInvalid
    case .unknown: false
    }
  }
}

/// The reply grammar is two objects deep with unescaped ASCII strings at the leaves.
/// Parse that grammar directly so Foundation cannot silently collapse duplicate fields.
private struct ScriptReadinessReplyJSON {
  let bytes: [UInt8]
  private var cursor = 0

  init(bytes: [UInt8]) { self.bytes = bytes }

  mutating func parse() throws -> [String: String] {
    guard take(0x7b), try string() == "scriptReadiness", take(0x3a), take(0x7b) else {
      throw AgentHTTPTransportError.invalidResponse
    }
    var fields: [String: String] = [:]
    repeat {
      let key = try string()
      guard fields[key] == nil, take(0x3a) else { throw AgentHTTPTransportError.invalidResponse }
      fields[key] = try string()
    } while take(0x2c)
    guard take(0x7d), take(0x7d) else { throw AgentHTTPTransportError.invalidResponse }
    skipWhitespace()
    guard cursor == bytes.count else { throw AgentHTTPTransportError.invalidResponse }
    return fields
  }

  private mutating func string() throws -> String {
    guard take(0x22) else { throw AgentHTTPTransportError.invalidResponse }
    let start = cursor
    while cursor < bytes.count, bytes[cursor] != 0x22 {
      guard (0x20...0x7e).contains(bytes[cursor]), bytes[cursor] != 0x5c else {
        throw AgentHTTPTransportError.invalidResponse
      }
      cursor += 1
    }
    guard cursor < bytes.count, let text = String(bytes: bytes[start..<cursor], encoding: .ascii) else {
      throw AgentHTTPTransportError.invalidResponse
    }
    cursor += 1
    return text
  }

  private mutating func take(_ byte: UInt8) -> Bool {
    skipWhitespace()
    guard cursor < bytes.count, bytes[cursor] == byte else { return false }
    cursor += 1
    return true
  }

  private mutating func skipWhitespace() {
    while cursor < bytes.count, [0x09, 0x0a, 0x0d, 0x20].contains(bytes[cursor]) {
      cursor += 1
    }
  }
}

/// The server refused a script result record as invalid or conflicting. The
/// same bytes can never be accepted.
package enum ScriptResultSubmissionError: Error, Equatable, Sendable {
  case rejected

  static let refusalStatuses: Set<Int> = [400, 409]
}
