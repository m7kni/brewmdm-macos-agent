import BrewMDMProtocol
import Foundation

/// The entire untrusted user-origin handoff. Its fixed representation prevents
/// command, argument, and environment text from entering the daemon.
public struct BrewCommandObservationV1: Equatable, Sendable {
  public static let version: UInt8 = 1
  public static let socketPath =
    "/private/var/db/brewmdm-runtime/command-observation.v1.sock"
  public let subcommand: BrewMDMBrewSubcommand
  public let argumentShape: BrewMDMBrewArgumentShape

  public init(subcommand: BrewMDMBrewSubcommand, argumentShape: BrewMDMBrewArgumentShape) {
    self.subcommand = subcommand
    self.argumentShape = argumentShape
  }

  public static func decode(_ bytes: Data) -> Self? {
    guard bytes.count == 3, bytes[0] == version,
          Int(bytes[1]) < BrewMDMBrewSubcommand.allCases.count,
          Int(bytes[2]) < BrewMDMBrewArgumentShape.allCases.count
    else { return nil }
    return Self(
      subcommand: BrewMDMBrewSubcommand.allCases[Int(bytes[1])],
      argumentShape: BrewMDMBrewArgumentShape.allCases[Int(bytes[2])]
    )
  }
}
