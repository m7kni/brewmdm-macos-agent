import BrewMDMReportingTransport
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("brew command observation receiver")
struct BrewCommandObservationReceiverTests {
  @Test("drains exact bounded records without overlapping buffer access")
  func drainsExactRecords() throws {
    let receiver = BrewCommandObservationReceiver(
      receive: { buffer in
        buffer.baseAddress!.storeBytes(of: 1, as: UInt8.self)
        buffer.baseAddress!.advanced(by: 1).storeBytes(of: 0, as: UInt8.self)
        buffer.baseAddress!.advanced(by: 2).storeBytes(of: 0, as: UInt8.self)
        return 3
      }
    )
    #expect(receiver.drain() == [.init(
      subcommand: BrewMDMBrewSubcommand.allCases[0],
      argumentShape: BrewMDMBrewArgumentShape.allCases[0]
    )])
  }
}
