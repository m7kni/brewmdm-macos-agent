import BrewMDMReportingTransport
import Foundation

package final class BrewCommandObservationReceiver: @unchecked Sendable {
  let readDescriptor: Int32?
  private let receive: (UnsafeMutableRawBufferPointer) -> Int
  private let closeSocket: @Sendable () -> Void

  package init(
    readDescriptor: Int32? = nil,
    receive: @escaping (UnsafeMutableRawBufferPointer) -> Int,
    close: @escaping @Sendable () -> Void = {}
  ) {
    self.readDescriptor = readDescriptor
    self.receive = receive
    closeSocket = close
  }

  /// Drains at most the supplied number of datagrams. Invalid input is
  /// discarded immediately; the receiver exposes only closed observations.
  package func drain(maximumDatagrams: Int = 1) -> [BrewCommandObservationV1] {
    guard maximumDatagrams > 0 else { return [] }
    var observations: [BrewCommandObservationV1] = []
    observations.reserveCapacity(maximumDatagrams)
    drainLoop: for _ in 0..<maximumDatagrams {
      switch receiveOne() {
      case .observation(let observation):
        observations.append(observation)
      case .dropped:
        continue
      case .empty:
        break drainLoop
      }
    }
    return observations
  }

  package func close() {
    closeSocket()
  }

  private enum ReceiveResult {
    case observation(BrewCommandObservationV1)
    case dropped
    case empty
  }

  private func receiveOne() -> ReceiveResult {
    // Receive one extra byte: a four-byte datagram must never be accepted as
    // a three-byte record merely because the kernel truncated it.
    var bytes = [UInt8](repeating: 0, count: 4)
    let expectedCount = 3
    let count = bytes.withUnsafeMutableBytes { buffer in
      receive(buffer)
    }
    guard count >= 0 else { return .empty }
    guard count == expectedCount,
      let observation = BrewCommandObservationV1.decode(Data(bytes.prefix(expectedCount)))
    else { return .dropped }
    return .observation(observation)
  }
}
