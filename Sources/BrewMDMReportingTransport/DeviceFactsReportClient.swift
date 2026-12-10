import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation

public enum DeviceFactsReportError: Error, Equatable, Sendable {
  case invalidFacts
  case unavailable
  case terminal
  case cancelled
}

public struct DeviceFactsReportClient: Sendable {
  private let makeBody: @Sendable () throws -> Data
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport

  public init(
    collect: @escaping @Sendable () throws -> DeviceFactsV1,
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport
  ) {
    self.init(
      makeBody: {
        let body = try DeviceFactsWireEncoder.encode(collect())
        _ = try DeviceFactsProtocolV1.decode(body)
        return body
      },
      sessionAcquirer: sessionAcquirer,
      transport: transport
    )
  }

  package init(
    macOSCollector: MacOSDeviceFactsCollector,
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport
  ) {
    self.init(
      makeBody: {
        let body = try DeviceFactsWireEncoder.encode(macOSCollector.collectMacOSV3())
        guard case .macos = try DeviceFactsProtocolV3.decode(body) else {
          throw DeviceFactsReportError.invalidFacts
        }
        return body
      },
      sessionAcquirer: sessionAcquirer,
      transport: transport
    )
  }

  private init(
    makeBody: @escaping @Sendable () throws -> Data,
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport
  ) {
    self.makeBody = makeBody
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
  }

  public func report() async throws {
    let body: Data
    do {
      body = try makeBody()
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
  static func encode(_ facts: some Encodable) throws -> Data {
    let body = try JSONEncoder().encode(facts)
    guard body.count <= Int(DeviceFactsLimitsV1.outerIngressBytes) else {
      throw DeviceFactsReportError.invalidFacts
    }
    return body
  }
}
