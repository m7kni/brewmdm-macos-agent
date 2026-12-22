import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation

public enum HomebrewDependencyEdgesReportError: Error, Equatable, Sendable {
  case invalidReport
  case tooManyPackages
  case commandFailed
  case invalidDependencyOutput
  case collectionFailed
  case unavailable
  case terminal
  case cancelled
}

public struct HomebrewDependencyEdgesReportClient: Sendable {
  private let collect: @Sendable () async throws -> HomebrewDependencyEdgesV1
  private let sessionAcquirer: any DeviceSessionAcquiring
  private let transport: any AgentHTTPTransport

  public init(
    collect: @escaping @Sendable () async throws -> HomebrewDependencyEdgesV1,
    sessionAcquirer: any DeviceSessionAcquiring,
    transport: any AgentHTTPTransport
  ) {
    self.collect = collect
    self.sessionAcquirer = sessionAcquirer
    self.transport = transport
  }

  public func report() async throws {
    let report: HomebrewDependencyEdgesV1
    do {
      report = try await collect()
    } catch is CancellationError {
      throw HomebrewDependencyEdgesReportError.cancelled
    } catch let error as HomebrewDependencyEdgeCollectorError {
      let reason: HomebrewDependencyEdgesReportError = switch error {
      case .tooManyPackages: .tooManyPackages
      case .commandFailed: .commandFailed
      case .invalidDependencyOutput: .invalidDependencyOutput
      case .invalidReport: .invalidReport
      }
      throw reason
    } catch {
      throw HomebrewDependencyEdgesReportError.collectionFailed
    }

    let body: Data
    do {
      body = try JSONEncoder().encode(report)
      _ = try HomebrewDependencyEdgesProtocolV1.decode(body)
    } catch is CancellationError {
      throw HomebrewDependencyEdgesReportError.cancelled
    } catch {
      throw HomebrewDependencyEdgesReportError.invalidReport
    }
    do {
      let credential = try await sessionAcquirer.acquireSession()
      let response = try await transport.dependencyEdges(body: body, credential: credential)
      if response.statusCode == 200 { return }
      throw response.isTemporarilyUnavailable
        ? HomebrewDependencyEdgesReportError.unavailable : HomebrewDependencyEdgesReportError.terminal
    } catch is CancellationError { throw HomebrewDependencyEdgesReportError.cancelled }
    catch let error as HomebrewDependencyEdgesReportError { throw error }
    catch { throw HomebrewDependencyEdgesReportError.unavailable }
  }
}
