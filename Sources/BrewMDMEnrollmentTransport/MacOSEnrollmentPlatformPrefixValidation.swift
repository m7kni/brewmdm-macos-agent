import BrewMDMProtocol
import Darwin
import Foundation

public struct EnrollmentPlatformPrefixBinding: Equatable, Sendable {
  public let platform: String
  public let homebrewPrefix: String

  public init(platform: String, homebrewPrefix: String) throws {
    let canonicalProposal = try Self.encodeCanonicalProposal(
      platform: platform,
      homebrewPrefix: homebrewPrefix
    )
    let decoded = try DeviceEnrollmentCommitmentProtocolV1.decodePlatformPrefixProposal(
      canonicalProposal
    )
    guard decoded.platform == platform, decoded.homebrewPrefix == homebrewPrefix else {
      throw EnrollmentTransportError.invalidInput
    }
    self.platform = platform
    self.homebrewPrefix = homebrewPrefix
  }

  public static func currentMacOSAuthority() throws -> Self {
    #if !os(macOS) || !arch(arm64)
    throw EnrollmentTransportError.invalidInput
    #else
    try Self(platform: "macos", homebrewPrefix: "/opt/homebrew")
    #endif
  }

  func canonicalProposalData() throws -> Data {
    try Self.encodeCanonicalProposal(platform: platform, homebrewPrefix: homebrewPrefix)
  }

  private static func encodeCanonicalProposal(
    platform: String,
    homebrewPrefix: String
  ) throws -> Data {
    try JSONSerialization.data(
      withJSONObject: [
        "platform": platform,
        "homebrewPrefix": homebrewPrefix,
      ],
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
  }
}

struct EnrollmentPlatformPrefixValidation: Sendable {
  let binding: EnrollmentPlatformPrefixBinding
  let canonicalProposal: Data
  private let recheckOperation: @Sendable () throws -> Void

  init(
    binding: EnrollmentPlatformPrefixBinding,
    canonicalProposal: Data,
    recheck: @escaping @Sendable () throws -> Void
  ) {
    self.binding = binding
    self.canonicalProposal = canonicalProposal
    recheckOperation = recheck
  }

  func recheck() throws {
    try recheckOperation()
  }
}

protocol EnrollmentPlatformPrefixValidationProviding: Sendable {
  func beginValidation() throws -> EnrollmentPlatformPrefixValidation
}

struct ProductionMacOSEnrollmentPlatformPrefixValidator:
  EnrollmentPlatformPrefixValidationProviding
{
  func beginValidation() throws -> EnrollmentPlatformPrefixValidation {
    let binding = try EnrollmentPlatformPrefixBinding.currentMacOSAuthority()
    let topology = try DarwinMacOSHomebrewPrefixTopology(
      absolutePrefix: binding.homebrewPrefix
    )
    let proposal = try binding.canonicalProposalData()
    _ = try DeviceEnrollmentCommitmentProtocolV1.decodePlatformPrefixProposal(proposal)
    return EnrollmentPlatformPrefixValidation(
      binding: binding,
      canonicalProposal: proposal,
      recheck: { try topology.recheck() }
    )
  }
}

final class DarwinMacOSHomebrewPrefixTopology: Sendable {
  private struct Identity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let type: mode_t
    let linkCount: nlink_t

    init(_ status: stat) {
      device = status.st_dev
      inode = status.st_ino
      type = status.st_mode & S_IFMT
      linkCount = status.st_nlink
    }
  }

  private let absolutePrefix: String
  private let prefixDescriptor: Int32
  private let binDescriptor: Int32
  private let brewDescriptor: Int32
  private let prefixIdentity: Identity
  private let binIdentity: Identity
  private let brewIdentity: Identity

  init(absolutePrefix: String) throws {
    guard absolutePrefix.utf8.first == 0x2F, absolutePrefix.utf8.last != 0x2F else {
      throw EnrollmentTransportError.terminal
    }
    self.absolutePrefix = absolutePrefix

    let prefix = open(
      absolutePrefix,
      O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
    )
    guard prefix >= 0 else { throw EnrollmentTransportError.terminal }
    prefixDescriptor = prefix

    do {
      prefixIdentity = Identity(try Self.checkedStatus(
        descriptor: prefix,
        expectedType: S_IFDIR,
        requireSingleLink: false
      ))

      let bin = openat(
        prefix,
        "bin",
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
      )
      guard bin >= 0 else { throw EnrollmentTransportError.terminal }
      binDescriptor = bin

      do {
        binIdentity = Identity(try Self.checkedStatus(
          descriptor: bin,
          expectedType: S_IFDIR,
          requireSingleLink: false
        ))

        let brew = openat(
          bin,
          "brew",
          O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard brew >= 0 else { throw EnrollmentTransportError.terminal }
        brewDescriptor = brew

        do {
          brewIdentity = Identity(try Self.checkedStatus(
            descriptor: brew,
            expectedType: S_IFREG,
            requireSingleLink: true
          ))
        } catch {
          _ = close(brew)
          throw error
        }
      } catch {
        _ = close(bin)
        throw error
      }
    } catch {
      _ = close(prefix)
      throw error
    }
  }

  deinit {
    _ = close(brewDescriptor)
    _ = close(binDescriptor)
    _ = close(prefixDescriptor)
  }

  func recheck() throws {
    try Self.requireIdentity(prefixDescriptor, prefixIdentity, expectedType: S_IFDIR)
    try Self.requireIdentity(binDescriptor, binIdentity, expectedType: S_IFDIR)
    try Self.requireIdentity(brewDescriptor, brewIdentity, expectedType: S_IFREG)

    let currentPrefix = open(
      absolutePrefix,
      O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
    )
    guard currentPrefix >= 0 else { throw EnrollmentTransportError.terminal }
    defer { _ = close(currentPrefix) }
    try Self.requireIdentity(currentPrefix, prefixIdentity, expectedType: S_IFDIR)

    let currentBin = openat(
      currentPrefix,
      "bin",
      O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
    )
    guard currentBin >= 0 else { throw EnrollmentTransportError.terminal }
    defer { _ = close(currentBin) }
    try Self.requireIdentity(currentBin, binIdentity, expectedType: S_IFDIR)

    let currentBrew = openat(
      currentBin,
      "brew",
      O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
    )
    guard currentBrew >= 0 else { throw EnrollmentTransportError.terminal }
    defer { _ = close(currentBrew) }
    try Self.requireIdentity(currentBrew, brewIdentity, expectedType: S_IFREG)
  }

  private static func checkedStatus(
    descriptor: Int32,
    expectedType: mode_t,
    requireSingleLink: Bool
  ) throws -> stat {
    var status = stat()
    guard fstat(descriptor, &status) == 0,
      (status.st_mode & S_IFMT) == expectedType,
      status.st_nlink > 0,
      !requireSingleLink || status.st_nlink == 1
    else {
      throw EnrollmentTransportError.terminal
    }
    return status
  }

  private static func requireIdentity(
    _ descriptor: Int32,
    _ expected: Identity,
    expectedType: mode_t
  ) throws {
    let status = try checkedStatus(
      descriptor: descriptor,
      expectedType: expectedType,
      requireSingleLink: expectedType == S_IFREG
    )
    guard Identity(status) == expected else { throw EnrollmentTransportError.terminal }
  }
}
