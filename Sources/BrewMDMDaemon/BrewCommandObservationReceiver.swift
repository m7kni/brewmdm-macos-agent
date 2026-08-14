import BrewMDMReportingTransport
import Foundation

package final class BrewCommandObservationReceiver: @unchecked Sendable {
  private let receive: (UnsafeMutableRawBufferPointer) -> Int

  package init(receive: @escaping (UnsafeMutableRawBufferPointer) -> Int) {
    self.receive = receive
  }

  package func drain() -> [BrewCommandObservationV1] {
    var bytes = [UInt8](repeating: 0, count: 3)
    let expectedCount = bytes.count
    let count = bytes.withUnsafeMutableBytes { buffer in
      receive(buffer)
    }
    guard count == expectedCount else { return [] }
    return BrewCommandObservationV1.decode(Data(bytes)).map { [$0] } ?? []
  }
}
