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
      makeBody: { try DeviceFactsProtocolV4.encode(macOSCollector.collectMacOSV4()) },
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
    // Built once, when the first session is in hand, so that a Mac with no session runs no
    // probe and a retry sends the same bytes.
    var collected: Data?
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
      let body: Data
      if let collected {
        body = collected
      } else {
        do {
          // The probes wait on their commands.
          body = try await BlockingWaitExecutor.run(makeBody)
        } catch {
          throw DeviceFactsReportError.invalidFacts
        }
        collected = body
      }
      if Task.isCancelled { throw DeviceFactsReportError.cancelled }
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
      case _ where response.isTemporarilyUnavailable:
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
