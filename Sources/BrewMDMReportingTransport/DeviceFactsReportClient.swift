import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

public enum DeviceFactsReportError: Error, Equatable, Sendable {
  case invalidFacts
  case unavailable
  case terminal
  case cancelled
}

public struct DeviceFactsReportClient: Sendable {
  private let collect: @Sendable () throws -> DeviceFactsV1
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport

  public init(
    collect: @escaping @Sendable () throws -> DeviceFactsV1,
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport
  ) {
    self.collect = collect
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
  }

  public func report() async throws {
    let body: Data
    do {
      body = try DeviceFactsWireEncoder.encode(collect())
      _ = try DeviceFactsProtocolV1.decode(body)
    } catch {
      throw DeviceFactsReportError.invalidFacts
    }
    var rejectedCredential = false
    for attempt in 0 ..< 2 {
      if Task.isCancelled { throw DeviceFactsReportError.cancelled }
      let credential: DeviceSessionCredential
      do {
        credential = try await sessionAcquirer.acquireSession()
      } catch is CancellationError {
        throw DeviceFactsReportError.cancelled
      } catch {
        throw DeviceFactsReportError.unavailable
      }
      let response: AgentHTTPResponse
      do {
        response = try await transport.deviceFacts(body: body, credential: credential)
      } catch is CancellationError {
        throw DeviceFactsReportError.cancelled
      } catch {
        throw DeviceFactsReportError.unavailable
      }
      switch response.statusCode {
      case 200:
        return
      case 401 where !rejectedCredential && attempt == 0:
        rejectedCredential = true
        await sessionAcquirer.invalidateSession(rejectedCredential: credential)
      case 429, 503:
        throw DeviceFactsReportError.unavailable
      default:
        throw DeviceFactsReportError.terminal
      }
    }
    throw DeviceFactsReportError.terminal
  }
}

private enum DeviceFactsWireEncoder {
  static func encode(_ facts: DeviceFactsV1) throws -> Data {
    let encoded = try JSONEncoder().encode(facts)
    guard var root = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
      throw DeviceFactsReportError.invalidFacts
    }
    if let profiles = facts.configurationProfiles {
      root["configurationProfiles"] = profiles.map { profile in
        [
          "identifier": profile.identifier,
          "uuid": profile.uuid,
          "displayName": profile.displayName ?? NSNull(),
          "organization": profile.organization ?? NSNull(),
          "installedAt": profile.installedAt ?? NSNull(),
          "scope": profile.scope.rawValue,
        ] as [String: Any]
      }
    }
    let body = try JSONSerialization.data(withJSONObject: root)
    guard body.count <= Int(DeviceFactsLimitsV1.outerIngressBytes) else {
      throw DeviceFactsReportError.invalidFacts
    }
    return body
  }
}
