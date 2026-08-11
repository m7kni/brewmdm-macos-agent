import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

public enum HomebrewDependencyEdgesReportError: Error, Equatable, Sendable { case invalidReport, unavailable, terminal, cancelled }

public struct HomebrewDependencyEdgesReportClient: Sendable {
  private let collect: @Sendable () async throws -> HomebrewDependencyEdgesV1
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport
  public init(collect: @escaping @Sendable () async throws -> HomebrewDependencyEdgesV1, sessionAcquirer: any DeviceSessionAcquiring, transport: any AgentHTTPTransport) { self.collect = collect; self.sessionAcquirer = sessionAcquirer; self.transport = transport }
  public func report() async throws {
    let body: Data
    do { body = try JSONEncoder().encode(try await collect()); _ = try HomebrewDependencyEdgesProtocolV1.decode(body) }
    catch is CancellationError { throw HomebrewDependencyEdgesReportError.cancelled }
    catch { throw HomebrewDependencyEdgesReportError.invalidReport }
    do {
      let credential = try await sessionAcquirer.acquireSession()
      let response = try await transport.dependencyEdges(body: body, credential: credential)
      switch response.statusCode { case 200: return; case 429, 503: throw HomebrewDependencyEdgesReportError.unavailable; default: throw HomebrewDependencyEdgesReportError.terminal }
    } catch is CancellationError { throw HomebrewDependencyEdgesReportError.cancelled }
    catch let error as HomebrewDependencyEdgesReportError { throw error }
    catch { throw HomebrewDependencyEdgesReportError.unavailable }
  }
}
