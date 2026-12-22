import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMPolicy

@Suite("Policy trust manager open default")
struct PolicyTrustManagerOpenDefaultTests {
  @Test("the open default needs verified trust and no accepted policy")
  func openDefaultNeedsVerifiedTrustAndNoPolicy() async throws {
    let fixture = try PolicyTrustFixture()
    let store = PolicyTrustManagerTestStore()
    let manager = PolicyTrustManager(store: store)

    // No verified trust yet: nothing opens.
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.openDefaultEnforcementContext(authority: fixture.authority())
    }

    try await manager.bootstrap(fixture.bootstrap, authority: fixture.authority())
    let context = try await manager.openDefaultEnforcementContext(authority: fixture.authority())

    #expect(context.effectiveRevision == 0)
    #expect(context.instanceId == fixture.instanceId)
    #expect(context.deviceId == fixture.deviceId)
    #expect(context.catalogueFormulaIdentities.isEmpty)
    #expect(context.localHomebrewWrites == nil)
    #expect(context.versionCeilings == nil)
    #expect(context.upgradeSafety == nil)
    #expect(context.evaluator.prohibitedFormulae.isEmpty)
    #expect(context.evaluator.prohibitedCasks.isEmpty)
    for (kind, identity) in [
      (PolicyPackageKindV2.formula, "homebrew/core/git"),
      (.cask, "homebrew/cask/firefox"),
    ] {
      #expect(context.evaluator.admission(for: PolicyPackageEvaluationInputV2(
        kind: kind, identity: identity, isLocalPath: false
      )) == .admitted)
    }
    // The strict read is unchanged: no policy is still no enforcement context.
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.enforcementContext(authority: fixture.authority())
    }

    for staleAuthority in [
      fixture.authority(substitution: .instance),
      fixture.authority(substitution: .device),
      fixture.authority(substitution: .epoch),
    ] {
      await #expect(throws: PolicyTrustManagerError.authorityChanged) {
        try await manager.openDefaultEnforcementContext(authority: staleAuthority)
      }
    }

    // Once a policy is accepted the device is never open again.
    #expect(try await manager.accept(fixture.bundle()) == .accepted)
    await #expect(throws: PolicyTrustManagerError.stateUnavailable) {
      try await manager.openDefaultEnforcementContext(authority: fixture.authority())
    }
  }
}
