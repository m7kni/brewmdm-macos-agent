import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("read-only command allowlist")
struct HomebrewReadOnlyCommandTests {
  @Test("a valid mutating command offer is refused before argv construction")
  func mutatingOfferIsRefused() throws {
    let offer = try commandOffer(subcommand: "update", mutating: true, target: nil)

    #expect(throws: HomebrewReadOnlyCommandError.mutatingCommand) {
      _ = try HomebrewReadOnlyCommand(offer: offer)
    }
  }

  @Test("an unknown command subcommand fails protocol decoding")
  func unknownSubcommandFailsDecode() throws {
    let offer = try commandOffer(subcommand: "list", mutating: false, target: nil)
    var object = try #require(JSONSerialization.jsonObject(
      with: JSONEncoder().encode(offer)
    ) as? [String: Any])
    object["subcommand"] = "server-injected"
    let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])

    #expect(throws: Error.self) { _ = try decodeCommandOfferV1(bytes) }
  }

  @Test("only fixed allowlisted argv is constructed")
  func readonlyOfferConstructsFixedArguments() throws {
    let target = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/ripgrep")
    let offer = try commandOffer(subcommand: "deps", mutating: false, target: target)

    #expect(try HomebrewReadOnlyCommand(offer: offer).arguments
      == ["deps", "--formula", "homebrew/core/ripgrep"])
  }

  @Test("uses names its target without a kind flag, which would filter dependents")
  func usesDoesNotFilterDependentsByKind() throws {
    let formula = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/openssl")
    let cask = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/firefox")

    #expect(try HomebrewReadOnlyCommand(
      offer: commandOffer(subcommand: "uses", mutating: false, target: formula)
    ).arguments == ["uses", "homebrew/core/openssl"])
    #expect(try HomebrewReadOnlyCommand(
      offer: unverifiedCommandOffer(subcommand: "uses", target: cask)
    ).arguments == ["uses", "homebrew/cask/firefox"])
  }

  @Test("a formula or cask target carries its kind flag before the identity", arguments: [
    "info", "deps", "list", "outdated",
  ])
  func readOnlyTargetCarriesKindFlag(subcommand: String) throws {
    let formula = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/ripgrep")
    let cask = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/firefox")

    #expect(try HomebrewReadOnlyCommand(
      offer: commandOffer(subcommand: subcommand, mutating: false, target: formula)
    ).arguments == [subcommand, "--formula", "homebrew/core/ripgrep"])
    // The pinned protocol refuses a cask target in a command offer, so the
    // builder cannot make this one; the runner must still emit the flag.
    #expect(try HomebrewReadOnlyCommand(
      offer: unverifiedCommandOffer(subcommand: subcommand, target: cask)
    ).arguments == [subcommand, "--cask", "homebrew/cask/firefox"])
  }

  @Test("an option-shaped target identity is refused", arguments: [
    "info", "deps", "uses", "list", "outdated",
  ], ["--eval-all", "-v", "--fetch-HEAD"])
  func readOnlyTargetRejectsOptionShapedIdentity(subcommand: String, identity: String) throws {
    for kind in [HomebrewPackageKindV1.formula, .cask] {
      let offer = unverifiedCommandOffer(
        subcommand: subcommand,
        target: HomebrewPackageReferenceV1(kind: kind, identity: identity)
      )
      #expect(throws: HomebrewReadOnlyCommandError.invalidTarget) {
        _ = try HomebrewReadOnlyCommand(offer: offer)
      }
    }
  }

  @Test("a path-shaped target identity is refused", arguments: [
    "info", "deps", "uses", "list", "outdated",
  ], ["/tmp/x.rb", "../x", "./x.rb"])
  func readOnlyTargetRejectsPathShapedIdentity(subcommand: String, identity: String) throws {
    let offer = unverifiedCommandOffer(
      subcommand: subcommand,
      target: HomebrewPackageReferenceV1(kind: .formula, identity: identity)
    )

    #expect(throws: HomebrewReadOnlyCommandError.invalidTarget) {
      _ = try HomebrewReadOnlyCommand(offer: offer)
    }
  }

  @Test("search refuses an option-shaped operand and tap-info requires a tap name")
  func searchAndTapInfoOperandsAreChecked() throws {
    func offer(_ subcommand: String, _ identity: String) -> CommandOfferV1 {
      unverifiedCommandOffer(
        subcommand: subcommand,
        target: HomebrewPackageReferenceV1(kind: .formula, identity: identity)
      )
    }

    #expect(throws: HomebrewReadOnlyCommandError.invalidTarget) {
      _ = try HomebrewReadOnlyCommand(offer: offer("search", "--eval-all"))
    }
    #expect(throws: HomebrewReadOnlyCommandError.invalidTarget) {
      _ = try HomebrewReadOnlyCommand(offer: offer("tap-info", "--installed"))
    }
    #expect(throws: HomebrewReadOnlyCommandError.invalidTarget) {
      _ = try HomebrewReadOnlyCommand(offer: offer("tap-info", "/tmp/x"))
    }
    #expect(try HomebrewReadOnlyCommand(offer: offer("search", "ripgrep")).arguments
      == ["search", "ripgrep"])
    #expect(try HomebrewReadOnlyCommand(offer: offer("tap-info", "homebrew/core")).arguments
      == ["tap-info", "homebrew/core"])
  }
}

func commandOffer(
  subcommand: String, mutating: Bool, target: HomebrewPackageReferenceV1?
) throws -> CommandOfferV1 {
  try buildCommandOfferV1(CommandOfferDraftV1(
    operationId: "10000000-0000-4000-8000-000000000001",
    deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
    requestDigest: commandDigest(0x10),
    targetBinding: TargetBindingV1(
      endpointId: "30000000-0000-4000-8000-000000000001",
      deviceKeyId: "40000000-0000-4000-8000-000000000001",
      deviceKeyFingerprint: commandDigest(0x20), authorityVersion: 1
    ),
    subcommand: subcommand, mutating: mutating, target: target, flags: [],
    policyIdentity: PolicyIdentityV1(
      effectiveRevision: 1, authenticatedEnvelopeDigest: commandDigest(0x30)
    ), offeredAt: 1, leaseExpiresAt: 2
  ))
}

/// A read-only offer built without the protocol's builder. The builder
/// validates the target against the three-part package identity pattern and
/// refuses a cask target, so it cannot make an option-shaped, path-shaped,
/// cask, search-term or tap-name operand. The runner checks those itself
/// because it must not depend on what built the offer, and `HomebrewReadOnlyCommand`
/// never reads the digest.
func unverifiedCommandOffer(
  subcommand: String, target: HomebrewPackageReferenceV1?
) -> CommandOfferV1 {
  CommandOfferV1(
    operationId: "10000000-0000-4000-8000-000000000001",
    deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
    requestDigest: commandDigest(0x10),
    targetBinding: TargetBindingV1(
      endpointId: "30000000-0000-4000-8000-000000000001",
      deviceKeyId: "40000000-0000-4000-8000-000000000001",
      deviceKeyFingerprint: commandDigest(0x20), authorityVersion: 1
    ),
    subcommand: subcommand, mutating: false, target: target, flags: [],
    policyIdentity: PolicyIdentityV1(
      effectiveRevision: 1, authenticatedEnvelopeDigest: commandDigest(0x30)
    ), offeredAt: 1, leaseExpiresAt: 2,
    offerDigest: commandDigest(0x40)
  )
}

func commandDigest(_ byte: UInt8) -> String {
  DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
    Data(repeating: byte, count: Int(CommandLimitsV1.digestBytes))
  )
}
